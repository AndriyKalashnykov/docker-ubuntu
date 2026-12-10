#!/usr/bin/env bash
# RED-proof for the smoke check (scripts/smoke-image.sh + smoke-in-image.sh).
# Builds throwaway images FROM the already-built images, each carrying one defect,
# and requires the smoke check to FAIL for that defect's own reason; the healthy
# image must PASS. Throwaway images are removed on exit (trap).
#
# Usage: scripts/smoke-red-test.sh BASE_IMAGE JAVA_IMAGE DOTNET_IMAGE
# Needs base, java and dotnet built first (make build-base build-java build-dotnet).
set -euo pipefail
[ "$#" -eq 3 ] || { echo "usage: $0 BASE_IMAGE JAVA_IMAGE DOTNET_IMAGE" >&2; exit 2; }
BASE_IMG="$1"; JAVA_IMG="$2"; DOTNET_IMG="$3"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
SMOKE="$here/smoke-image.sh"
BASE_TOML="$repo/base/.mise.toml"
JAVA_TOML="$repo/java/.mise.toml"
DOTNET_TOML="$repo/dotnet/.mise.toml"
# Paths inside the images (USER user, mise data dir ~/.local/share/mise).
INSTALLS=/home/user/.local/share/mise/installs
JAVA_CONF=/home/user/.config/mise/conf.d/java.toml
MISE_BIN=/home/user/.local/bin/mise
# Wrapper for case (h): blanks yq's version in `mise ls --current --json`, otherwise
# execs the real mise with its argv0 kept (shims dispatch on argv0). base64 so the
# script survives the Dockerfile RUN line without quoting.
EMPTY_VER_WRAPPER="$(base64 -w0 <<'WRAP'
#!/bin/bash
if [ "$*" = "ls --current --json" ]; then
  /home/user/.local/bin/mise.real "$@" | jq '.yq[0].version = "+x"'
else
  exec -a "$0" /home/user/.local/bin/mise.real "$@"
fi
WRAP
)"
HELM_VER="$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["tools"]["helm"])' "$BASE_TOML")"
[ -n "$HELM_VER" ] || { echo "ERROR (harness): no helm pin in $BASE_TOML" >&2; exit 2; }
HELM_BIN="$INSTALLS/helm/$HELM_VER/linux-amd64/helm"
HELM_RE="${HELM_VER//./\\.}"   # pin with dots escaped, for the reason EREs

# Expected counts, derived from the manifests the same way smoke-image.sh does
# (a list-valued tool counts once per version), not hardcoded.
count() { python3 -c 'import sys, tomllib
k = set()
for f in sys.argv[1:]:
    for t, v in tomllib.load(open(f, "rb"))["tools"].items():
        k.update(f"{t}@{x}" for x in v) if isinstance(v, list) else k.add(t)
print(len(k))' "$@"; }
N_BASE="$(count "$BASE_TOML")"; N_JAVA="$(count "$BASE_TOML" "$JAVA_TOML")"

# The dotnet pins, newest first as the manifest keeps them: the default SDK is
# the highest, the second one is the line a global.json can select.
read -r DOTNET_TOP DOTNET_LOW < <(python3 -c 'import sys, tomllib
v = tomllib.load(open(sys.argv[1], "rb"))["tools"]["dotnet"]
v = sorted(v, key=lambda s: tuple(int(x) for x in s.split(".")), reverse=True)
print(v[0], v[1])' "$DOTNET_TOML")
[ -n "${DOTNET_LOW:-}" ] || { echo "ERROR (harness): need >= 2 dotnet pins in $DOTNET_TOML" >&2; exit 2; }
DOTNET_ROOT_DIR=/home/user/.local/share/mise/dotnet-root
DOTNET_N="$(python3 -c 'import sys, tomllib; print(len(tomllib.load(open(sys.argv[1], "rb"))["tools"]["dotnet"]))' "$DOTNET_TOML")"
DOTNET_RE="${DOTNET_TOP//./\\.}"

for i in "$BASE_IMG" "$JAVA_IMG" "$DOTNET_IMG"; do
  docker image inspect "$i" >/dev/null 2>&1 || { echo "ERROR: image not built: $i" >&2; exit 2; }
done

tag_prefix="smoke-red-$$"
tmp="$(mktemp -d)"
cleanup() {
  local ids
  ids="$(docker images -q --filter "reference=${tag_prefix}*" || true)"
  if [ -n "$ids" ]; then
    # shellcheck disable=SC2086  # word-split the id list on purpose
    docker rmi -f $ids >/dev/null 2>&1 || echo "WARN: could not remove throwaway images $ids" >&2
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# mkimg NAME FROM-IMAGE RUN-COMMAND  -> builds ${tag_prefix}-NAME offline
mkimg() {
  printf 'FROM %s\nRUN %s\n' "$2" "$3" \
    | docker build -q --network none -t "${tag_prefix}-$1" - >/dev/null
}

results=()
wrong=0
# expect NAME fail|pass REASON-ERE SMOKE-ARGS...
expect() {
  local name="$1" want="$2" reason="$3"; shift 3
  local out rc=0 got verdict
  out="$("$@" 2>&1)" || rc=$?
  printf '%s\n' "$out" > "$tmp/$name.log"
  if [ "$rc" -eq 0 ]; then got=pass; else got=fail; fi
  if [ "$got" != "$want" ]; then
    verdict="WRONG (want $want, got $got rc=$rc)"
  elif ! grep -qE -- "$reason" <<< "$out"; then
    verdict="WRONG ($got, but not for the named reason /$reason/)"
  else
    verdict="OK"
  fi
  [ "$verdict" = OK ] || { wrong=$((wrong+1)); sed 's/^/    | /' "$tmp/$name.log"; }
  results+=("$(printf '%-22s want=%-4s got=%-4s rc=%-3s %s  reason: %s' "$name" "$want" "$got" "$rc" "$verdict" \
    "$(grep -m1 -oE -- "$reason" <<< "$out" || echo '-')")")
}

echo "smoke-red: building throwaway images (prefix $tag_prefix)..."
mkimg yq-missing     "$BASE_IMG" "rm -rf $INSTALLS/yq"
mkimg helm-near-ver  "$BASE_IMG" "printf '#!/bin/sh\necho v${HELM_VER}0+g0000000\n' > $HELM_BIN && chmod +x $HELM_BIN"
mkimg helm-wrong-ver "$BASE_IMG" "printf '#!/bin/sh\necho v9.9.9+g0000000\n' > $HELM_BIN && chmod +x $HELM_BIN"
mkimg unmapped-tool  "$BASE_IMG" "sed -i 's/^\\[settings\\]/terraform = \"1.9.0\"\\n\\n[settings]/' /home/user/.config/mise/config.toml && grep -q '^terraform = ' /home/user/.config/mise/config.toml"
mkimg java-no-layer  "$JAVA_IMG" "rm -f $JAVA_CONF"
# (g) the java pins back in a LOCAL ~/.mise.toml: fine from $HOME, invisible from the
# smoke's -w /tmp (the `docker run -w /workspace` bug the conf.d install fixes).
mkimg java-local-cfg "$JAVA_IMG" "mv $JAVA_CONF /home/user/.mise.toml && test -f /home/user/.mise.toml"
# (h) mise reports yq's version as "+x", which is EMPTY once +build is stripped;
# without a guard the whole-token regex matches anything. The wrapper keeps shims working (they symlink to this path).
mkimg yq-empty-ver   "$BASE_IMG" "mv $MISE_BIN $MISE_BIN.real && echo $EMPTY_VER_WRAPPER | base64 -d > $MISE_BIN && chmod +x $MISE_BIN && $MISE_BIN ls --current --json | jq -e '.yq[0].version == \"+x\"'"

# (i) a trusted ~/.mise.toml shadows yq with a version that is not installed: yq
# breaks only from $HOME (the image WORKDIR), so only the WORKDIR leg must fail.
mkimg home-shadow    "$BASE_IMG" "printf '[tools]\\nyq = \"4.0.0\"\\n' > /home/user/.mise.toml && mise trust /home/user/.mise.toml && grep -q 4.0.0 /home/user/.mise.toml"
# (j) a tool pinned in two manifests: the base config.toml would win over the
# variant's conf.d fragment, silently, so the smoke refuses it before running.
cp "$JAVA_TOML" "$tmp/java-overlap.toml"
printf 'yq = "4.0.0"\n' >> "$tmp/java-overlap.toml"
# (k) a global.json in $HOME selects the older SDK: the bare `dotnet` no longer
# runs the newest pin, which the DEFAULT check must catch (from WORKDIR).
mkimg dn-global-json "$DOTNET_IMG" "cd /home/user && dotnet new globaljson --sdk-version $DOTNET_LOW --roll-forward disable >/dev/null && test -f global.json"
# (l) the newest SDK directory is gone (mise still lists it): per-version and
# default checks must fail.
mkimg dn-sdk-gone    "$DOTNET_IMG" "rm -rf $DOTNET_ROOT_DIR/sdk/$DOTNET_TOP && test ! -e $DOTNET_ROOT_DIR/sdk/$DOTNET_TOP"
# (m) no image-level DOTNET_ROOT: only the entrypoint-less app leg can see it
# (the built app's native launcher cannot find the runtime).
printf 'FROM %s\nENV DOTNET_ROOT=\n' "$DOTNET_IMG" | docker build -q --network none -t "${tag_prefix}-dn-no-root" - >/dev/null
# (n) ICU removed: native-only `dotnet --list-sdks` still works, managed code aborts.
mkimg dn-no-icu      "$DOTNET_IMG" "sudo dpkg -r --force-depends libicu78 >/dev/null 2>&1; ! ls /usr/lib/x86_64-linux-gnu/libicuuc.so.* >/dev/null 2>&1"
# (o) a stale image vs the manifests: the image still has both SDK lines, the
# manifest pins only the newest (as after dropping a line).
grep -v "\"$DOTNET_LOW\"" "$DOTNET_TOML" > "$tmp/dotnet-one-line.toml"
# (p) the OLDER SDK is still listed by `dotnet --list-sdks` but cannot build (its
# Microsoft.NET.Sdk is gone): only the app leg, which pins each SDK by global.json,
# can see it — without the pin the newest SDK would build every framework.
mkimg dn-low-sdk-broken "$DOTNET_IMG" "rm -rf $DOTNET_ROOT_DIR/sdk/$DOTNET_LOW/Sdks/Microsoft.NET.Sdk && dotnet --list-sdks | grep -q ^$DOTNET_LOW"
grep -q "\"$DOTNET_TOP\"" "$tmp/dotnet-one-line.toml" || { echo "ERROR (harness): could not derive a one-line dotnet manifest" >&2; exit 2; }

# (q) the app leg's docker run loses -i, so `bash -s` reads no script and exits 0
# having run nothing: the leg must fail on the missing positive verdicts.
mkdir -p "$tmp/noi"
cp "$here/smoke-image.sh" "$here/smoke-in-image.sh" "$tmp/noi/"
sed -i 's/docker run --rm -i --network none -w \/tmp --entrypoint bash/docker run --rm --network none -w \/tmp --entrypoint bash/' "$tmp/noi/smoke-image.sh"
if grep -q -- '--rm -i --network none -w /tmp --entrypoint bash' "$tmp/noi/smoke-image.sh"; then
  echo "ERROR (harness): could not drop -i from the copied app leg" >&2; exit 2
fi

# (f) verdict swallowed: the inner script loses its verdict lines.
mkdir -p "$tmp/scripts"
cp "$here/smoke-image.sh" "$here/smoke-in-image.sh" "$tmp/scripts/"
sed -i -e '/^echo "checked=/d' -e '/SMOKE-PASS/d' "$tmp/scripts/smoke-in-image.sh"
if grep -qE 'checked=|SMOKE-PASS' "$tmp/scripts/smoke-in-image.sh"; then
  echo "ERROR (harness): verdict lines were not removed from the copied inner script" >&2; exit 2
fi

expect healthy-base     pass 'SMOKE RESULT: PASS'                  "$SMOKE" "$BASE_IMG" "$BASE_TOML"
expect a-yq-missing     fail 'FAIL yq rc=[1-9][0-9]*'              "$SMOKE" "${tag_prefix}-yq-missing" "$BASE_TOML"
expect b-helm-near-ver  fail "FAIL helm: want ${HELM_RE} in: v${HELM_RE}0" "$SMOKE" "${tag_prefix}-helm-near-ver" "$BASE_TOML"
expect c-helm-9.9.9     fail "FAIL helm: want ${HELM_RE} in: v9\\.9\\.9"  "$SMOKE" "${tag_prefix}-helm-wrong-ver" "$BASE_TOML"
expect d-unmapped-tool  fail 'FAIL terraform: no smoke check mapped' "$SMOKE" "${tag_prefix}-unmapped-tool" "$BASE_TOML"
expect e-java-no-layer  fail "checked=${N_BASE}<MIN_TOOLS=${N_JAVA}"             "$SMOKE" "${tag_prefix}-java-no-layer" "$BASE_TOML" "$JAVA_TOML"
expect g-java-local-cfg fail "\\): \\[cwd=/tmp\\] [^[]*checked=${N_BASE}<MIN_TOOLS=${N_JAVA}\$"             "$SMOKE" "${tag_prefix}-java-local-cfg" "$BASE_TOML" "$JAVA_TOML"
expect h-yq-empty-ver   fail "FAIL yq: empty version from mise ls \\('\\+x'\\)" "$SMOKE" "${tag_prefix}-yq-empty-ver" "$BASE_TOML"
expect i-home-shadow    fail '\): \[cwd=WORKDIR\] docker-rc='     "$SMOKE" "${tag_prefix}-home-shadow" "$BASE_TOML"
expect j-overlap-pin    fail 'tool pinned in more than one manifest: yq' "$SMOKE" "$JAVA_IMG" "$BASE_TOML" "$tmp/java-overlap.toml"
expect healthy-dotnet   pass 'SMOKE RESULT: PASS .*dotnet-app'     "$SMOKE" "$DOTNET_IMG" "$BASE_TOML" "$DOTNET_TOML"
expect k-dn-global-json fail "FAIL dotnet default: want ${DOTNET_RE}, got: " "$SMOKE" "${tag_prefix}-dn-global-json" "$BASE_TOML" "$DOTNET_TOML"
expect l-dn-sdk-gone    fail "FAIL dotnet: want ${DOTNET_RE} in" "$SMOKE" "${tag_prefix}-dn-sdk-gone" "$BASE_TOML" "$DOTNET_TOML"
expect m-dn-no-root     fail '\): \[dotnet-app\] rc='           "$SMOKE" "${tag_prefix}-dn-no-root" "$BASE_TOML" "$DOTNET_TOML"
expect n-dn-no-icu      fail '\[dotnet-app\] rc='               "$SMOKE" "${tag_prefix}-dn-no-icu" "$BASE_TOML" "$DOTNET_TOML"
expect o-dn-stale-line  fail 'FAIL dotnet versions: image has \['  "$SMOKE" "$DOTNET_IMG" "$BASE_TOML" "$tmp/dotnet-one-line.toml"
expect p-dn-low-sdk-broken fail "\\): \\[dotnet-app\\] rc=1 ok=$((DOTNET_N - 1))/${DOTNET_N}" "$SMOKE" "${tag_prefix}-dn-low-sdk-broken" "$BASE_TOML" "$DOTNET_TOML"
expect q-dn-app-no-i     fail "\\[dotnet-app\\] rc=0 ok=0/${DOTNET_N}"        "$tmp/noi/smoke-image.sh" "$DOTNET_IMG" "$BASE_TOML" "$DOTNET_TOML"
expect f-verdict-gone   fail 'last-line-not-SMOKE-PASS no-checked-line' "$tmp/scripts/smoke-image.sh" "$BASE_IMG" "$BASE_TOML"

echo
echo "smoke-red results:"
printf '  %s\n' "${results[@]}"
if [ "$wrong" -ne 0 ]; then
  echo "SMOKE-RED: FAIL ($wrong case(s) did not behave as required)"; exit 1
fi
echo "SMOKE-RED: PASS (${#results[@]} cases: every defect failed for its own reason, healthy passed)"
