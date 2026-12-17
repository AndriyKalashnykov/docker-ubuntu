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
for i in "$BASE_IMG" "$JAVA_IMG" "$DOTNET_IMG"; do
  docker image inspect "$i" >/dev/null 2>&1 || { echo "ERROR: image not built: $i" >&2; exit 2; }
done
# The image user, from the image's own DEV_USER ENV (as smoke-image.sh derives it),
# never assumed; every image must agree. Paths inside the images derive from it.
dev_user() { docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n 's/^DEV_USER=//p' | head -1 || true; }
IMG_USER="$(dev_user "$BASE_IMG")"
[ -n "$IMG_USER" ] || { echo "ERROR (harness): no DEV_USER in the ENV of $BASE_IMG" >&2; exit 2; }
for i in "$JAVA_IMG" "$DOTNET_IMG"; do
  [ "$(dev_user "$i")" = "$IMG_USER" ] || { echo "ERROR (harness): DEV_USER of $i is not '$IMG_USER'" >&2; exit 2; }
done
IMG_HOME="/home/$IMG_USER"
IMG_HOME_RE="${IMG_HOME//./\\.}"   # for the reason EREs

# The images must be built from THIS tree, or a case goes WRONG for the image's age,
# not for its defect: a java built on an older base (before start-dockerd.sh had its
# DOCKERD_WAIT_SECONDS=0 branch) added a docker-nested-nowait failure to every java
# case, and g-java-local-cfg, whose reason is anchored at the end of the line so that
# no other failure may ride along, read WRONG (measured 2026-12-17: local java built
# 12:47, #357 merged 13:29). Two checks, both a harness error (exit 2) naming the fix:
# (1) java and dotnet are built FROM this base: the base's layers are a prefix of
# theirs. (2) the files these images COPY from the tree match it: base's scripts/
# byte for byte, the three manifests but for comment lines. Not checked (residual):
# the Dockerfiles' own instructions (an ENV, USER or RUN edited in base/, java/ or
# dotnet/Dockerfile passes both checks), profile/ files and base/build/apt-retry.sh
# (a later RUN may edit a profile file; apt-retry.sh is build-time only), and
# anything a RUN fetches.
layers() { docker image inspect --format '{{range .RootFS.Layers}}{{println .}}{{end}}' "$1"; }
base_layers="$(layers "$BASE_IMG")"
[ -n "$base_layers" ] || { echo "ERROR (harness): no layers read from $BASE_IMG" >&2; exit 2; }
for i in "$JAVA_IMG" "$DOTNET_IMG"; do
  v="$(layers "$i")"
  [ "$(head -n "$(wc -l <<< "$base_layers")" <<< "$v")" = "$base_layers" ] || {
    echo "ERROR (harness): $i is not built on $BASE_IMG (its layers do not start with the base's): rebuild it, e.g. make build-java build-dotnet" >&2
    exit 2; }
done
# img_sum IMAGE PATH [FILTER]: sha256 of a file inside the image (read without the
# entrypoint), after FILTER (default cat). tree_sum PATH [FILTER]: the same for the tree.
img_sum() { docker run --rm --network none --entrypoint cat "$1" "$2" | "${3:-cat}" | sha256sum | cut -d' ' -f1 || true; }
tree_sum() { "${2:-cat}" < "$1" | sha256sum | cut -d' ' -f1; }
# A manifest is compared without its full-line comments and blank lines: a comment-only
# edit (#363 reworded dotnet's) changes no tool and needs no rebuild. Scripts are run,
# so they are compared byte for byte.
code_only() { grep -v '^[[:space:]]*\(#\|$\)' || true; }
stale=""
for f in "$repo"/base/scripts/*; do
  [ "$(img_sum "$BASE_IMG" "$IMG_HOME/scripts/${f##*/}")" = "$(tree_sum "$f")" ] \
    || stale="$stale base/scripts/${f##*/}"
done
for m in "$BASE_IMG|config.toml|$BASE_TOML|base" "$JAVA_IMG|conf.d/java.toml|$JAVA_TOML|java" \
         "$DOTNET_IMG|conf.d/dotnet.toml|$DOTNET_TOML|dotnet"; do
  IFS='|' read -r mi mp mt mn <<< "$m"
  [ "$(img_sum "$mi" "$IMG_HOME/.config/mise/$mp" code_only)" = "$(tree_sum "$mt" code_only)" ] \
    || stale="$stale $mn/.mise.toml"
done
[ -z "$stale" ] || {
  echo "ERROR (harness): the images are older than this tree; these files differ:$stale. Rebuild: make build-base build-java build-dotnet" >&2
  exit 2; }
echo "smoke-red: image freshness checked: java, dotnet on $BASE_IMG; base/scripts byte-equal; 3 manifests equal but for comment lines (Dockerfiles, profile/, apt-retry.sh not checked)"
INSTALLS=$IMG_HOME/.local/share/mise/installs
JAVA_CONF=$IMG_HOME/.config/mise/conf.d/java.toml
MISE_BIN=$IMG_HOME/.local/bin/mise
# Wrapper for case (h): blanks yq's version in `mise ls --current --json`, otherwise
# execs the real mise with its argv0 kept (shims dispatch on argv0). base64 so the
# script survives the Dockerfile RUN line without quoting.
EMPTY_VER_WRAPPER="$(base64 -w0 <<WRAP
#!/bin/bash
if [ "\$*" = "ls --current --json" ]; then
  $MISE_BIN.real "\$@" | jq '.yq[0].version = "+x"'
else
  exec -a "\$0" $MISE_BIN.real "\$@"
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
DOTNET_ROOT_DIR=$IMG_HOME/.local/share/mise/dotnet-root
DOTNET_N="$(python3 -c 'import sys, tomllib; print(len(tomllib.load(open(sys.argv[1], "rb"))["tools"]["dotnet"]))' "$DOTNET_TOML")"
DOTNET_RE="${DOTNET_TOP//./\\.}"

tag_prefix="smoke-red-$$"
tmp="$(mktemp -d)"
cleanup() {
  # Remove by TAG, never by image id: a throwaway image that adds no layer shares
  # its parent's id, and `rmi -f <id>` would delete the real image's tag with it.
  local t
  docker images --format '{{.Repository}}:{{.Tag}}' --filter "reference=${tag_prefix}*" 2>/dev/null \
    | while read -r t; do docker rmi "$t" >/dev/null 2>&1 || echo "WARN: could not remove throwaway image $t" >&2; done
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
skipped=0
# REASON is one ERE, or several joined by ' &&& ', ALL of which must match; an
# empty part (e.g. a trailing ' &&& ') is a harness error, never a free match. A
# part written 'leg=LABEL:ERE' must match inside that smoke leg's own output (from
# its "smoke: --- cwd=LABEL ---" header to the next "smoke: ---" header); the header
# must be present and the leg non-empty, or the part fails.
reason_scope() {  # reason_scope PART OUT -> prints the text PART must match in
  local part="$1" label
  if [[ $part == leg=*:* ]]; then
    label="${part#leg=}"; label="${label%%:*}"
    # fixed-string header match (a label may hold '/' or regex metacharacters)
    SR_HDR="smoke: --- cwd=${label} ---" awk '
      on && /^smoke: ---/ { exit }
      on { print; next }
      $0 == ENVIRON["SR_HDR"] { on = 1 }' <<< "$2"
  else
    printf '%s\n' "$2"
  fi
}
reason_ere() { if [[ $1 == leg=*:* ]]; then printf '%s' "${1#leg=*:}"; else printf '%s' "$1"; fi; }
# expect NAME fail|pass REASON SMOKE-ARGS...
expect() {
  local name="$1" want="$2" reason="$3"; shift 3
  local out rc=0 got verdict part ere scope shown="" missing=""
  local -a parts
  out="$("$@" 2>&1)" || rc=$?
  printf '%s\n' "$out" > "$tmp/$name.log"
  if [ "$rc" -eq 0 ]; then got=pass; else got=fail; fi
  # split on ' &&& '
  parts=(); local rest="$reason"
  while [[ $rest == *' &&& '* ]]; do parts+=("${rest%% &&& *}"); rest="${rest#* &&& }"; done
  parts+=("$rest")
  for part in "${parts[@]}"; do
    ere="$(reason_ere "$part")"; scope="$(reason_scope "$part" "$out")"
    if [ -z "$ere" ]; then
      missing="$missing /$part/(empty pattern: harness error)"
    elif [[ $part == leg=*:* ]] && [ -z "$(grep -v '^[[:space:]]*$' <<< "$scope" || true)" ]; then
      missing="$missing /$part/(leg header absent or leg empty)"
    elif grep -E -- "$ere" <<< "$scope" >/dev/null; then
      # the matched text with context, so the table shows the guard that fired
      shown="$shown${shown:+ | }$(grep -m1 -oE -- ".{0,30}($ere).{0,50}" <<< "$scope" || grep -m1 -oE -- "$ere" <<< "$scope" || true)"
    else
      missing="$missing /$part/"
    fi
  done
  if [ "$got" != "$want" ]; then
    verdict="WRONG (want $want, got $got rc=$rc)"
  elif [ -n "$missing" ]; then
    verdict="WRONG ($got, but not for the named reason:$missing)"
  else
    verdict="OK"
  fi
  [ "$verdict" = OK ] || { wrong=$((wrong+1)); sed 's/^/    | /' "$tmp/$name.log"; }
  results+=("$(printf '%-22s want=%-4s got=%-4s rc=%-3s %s  reason: %s' "$name" "$want" "$got" "$rc" "$verdict" "${shown:--}")")
}
# skip NAME WHY: a case that cannot run here; it is listed and counted, never hidden.
skipped_names=""
skip() {
  skipped=$((skipped+1)); skipped_names="$skipped_names${skipped_names:+ }$1"
  results+=("$(printf '%-22s SKIP  %s' "$1" "$2")")
}
# Random values generated at test time, so no token-shaped literal lives in the repo.
rnd_hex() { openssl rand -hex "$1"; }                     # 2*N chars [0-9a-f]
rnd_upper() { openssl rand -hex "$1" | tr 'a-f' 'A-F'; }  # 2*N chars [0-9A-F]

echo "smoke-red: building throwaway images (prefix $tag_prefix)..."
mkimg yq-missing     "$BASE_IMG" "rm -rf $INSTALLS/yq"
mkimg helm-near-ver  "$BASE_IMG" "printf '#!/bin/sh\necho v${HELM_VER}0+g0000000\n' > $HELM_BIN && chmod +x $HELM_BIN"
mkimg helm-wrong-ver "$BASE_IMG" "printf '#!/bin/sh\necho v9.9.9+g0000000\n' > $HELM_BIN && chmod +x $HELM_BIN"
mkimg unmapped-tool  "$BASE_IMG" "sed -i 's/^\\[settings\\]/terraform = \"1.9.0\"\\n\\n[settings]/' $IMG_HOME/.config/mise/config.toml && grep -q '^terraform = ' $IMG_HOME/.config/mise/config.toml"
mkimg java-no-layer  "$JAVA_IMG" "rm -f $JAVA_CONF"
# (g) the java pins back in a LOCAL ~/.mise.toml: fine from $HOME, invisible from the
# smoke's -w /tmp (the `docker run -w /workspace` bug the conf.d install fixes).
mkimg java-local-cfg "$JAVA_IMG" "mv $JAVA_CONF $IMG_HOME/.mise.toml && test -f $IMG_HOME/.mise.toml"
# (h) mise reports yq's version as "+x", which is EMPTY once +build is stripped;
# without a guard the whole-token regex matches anything. The wrapper keeps shims working (they symlink to this path).
mkimg yq-empty-ver   "$BASE_IMG" "mv $MISE_BIN $MISE_BIN.real && echo $EMPTY_VER_WRAPPER | base64 -d > $MISE_BIN && chmod +x $MISE_BIN && $MISE_BIN ls --current --json | jq -e '.yq[0].version == \"+x\"'"

# (i) a trusted ~/.mise.toml shadows yq with a version that is not installed: yq
# breaks only from $HOME (the image WORKDIR), so only the WORKDIR leg must fail.
mkimg home-shadow    "$BASE_IMG" "printf '[tools]\\nyq = \"4.0.0\"\\n' > $IMG_HOME/.mise.toml && mise trust $IMG_HOME/.mise.toml && grep -q 4.0.0 $IMG_HOME/.mise.toml"
# (j) a tool pinned in two manifests: the base config.toml would win over the
# variant's conf.d fragment, silently, so the smoke refuses it before running.
cp "$JAVA_TOML" "$tmp/java-overlap.toml"
printf 'yq = "4.0.0"\n' >> "$tmp/java-overlap.toml"
# (k) a global.json in $HOME selects the older SDK: the bare `dotnet` no longer
# runs the newest pin, which the DEFAULT check must catch (from WORKDIR).
mkimg dn-global-json "$DOTNET_IMG" "cd $IMG_HOME && dotnet new globaljson --sdk-version $DOTNET_LOW --roll-forward disable >/dev/null && test -f global.json"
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
cp "$here/smoke-image.sh" "$here/smoke-in-image.sh" "$here/smoke-nested-in-image.sh" "$here/check-public-image.sh" "$tmp/noi/"
sed -i 's/dr --rm -i --network none -w \/tmp --entrypoint bash/dr --rm --network none -w \/tmp --entrypoint bash/' "$tmp/noi/smoke-image.sh"
# The edit must have landed exactly once: the -i form gone AND one more line of the
# dropped form than the original has (other legs already use that form without -i).
q_new='dr --rm --network none -w /tmp --entrypoint bash'
q_before="$(grep -c -- "$q_new" "$here/smoke-image.sh" || true)"
q_after="$(grep -c -- "$q_new" "$tmp/noi/smoke-image.sh" || true)"
if grep -q -- 'dr --rm -i --network none -w /tmp --entrypoint bash' "$tmp/noi/smoke-image.sh" \
   || [ "$q_after" != "$((q_before + 1))" ]; then
  echo "ERROR (harness): could not drop -i from the copied app leg" >&2; exit 2
fi

# (f) verdict swallowed: the inner script loses its verdict lines.
mkdir -p "$tmp/scripts"
cp "$here/smoke-image.sh" "$here/smoke-in-image.sh" "$here/smoke-nested-in-image.sh" "$here/check-public-image.sh" "$tmp/scripts/"
sed -i -e '/^echo "checked=/d' -e '/SMOKE-PASS/d' "$tmp/scripts/smoke-in-image.sh"
if grep -qE 'checked=|SMOKE-PASS' "$tmp/scripts/smoke-in-image.sh"; then
  echo "ERROR (harness): verdict lines were not removed from the copied inner script" >&2; exit 2
fi

# --- Shell-context legs of the smoke (one defect each, full smoke on base).
# (s1) the profile no longer activates mise: only MISE_SHELL in an interactive shell shows it.
mkimg s1-no-activate "$BASE_IMG" "sed -i '/mise activate bash)/d' $IMG_HOME/.bashrc && ! grep -q 'mise activate bash)' $IMG_HOME/.bashrc"
# (s2) the global excludes hide vendor/ trees again.
mkimg s2-vendor-hidden "$BASE_IMG" "printf 'vendor/\\n' >> $IMG_HOME/.gitignore_global && grep -qx 'vendor/' $IMG_HOME/.gitignore_global"
# (s3) the old ENTRYPOINT (sources \$HOME/scripts/entry.sh, exec depends on it): `-u 0` runs nothing.
# shellcheck disable=SC2016  # $HOME and $@ are for the image's shell, not this one
printf 'FROM %s\nENTRYPOINT ["/bin/bash", "-c", "source \\"$HOME/scripts/entry.sh\\" && exec \\"$@\\"", "--"]\n' "$BASE_IMG" \
  | docker build -q --network none -t "${tag_prefix}-s3-old-entry" - >/dev/null

# (s4) SIGN_COMMITS=1 does nothing: setup never reaches the signing arm.
mkimg s4-sign-skipped "$BASE_IMG" "sudo sed -i 's/^elif \\[ \"\\\${SIGN_COMMITS:-}\" = 1 \\]; then\$/elif false; then/' $IMG_HOME/scripts/setup-credentials.sh && grep -q '^elif false; then' $IMG_HOME/scripts/setup-credentials.sh"
# (s5) the key is generated and printed but commit.gpgsign is never set.
# (s6) .bashrc prints before its interactive guard: a non-interactive shell's output changes.
mkimg s6-bashrc-leak "$BASE_IMG" "sed -i '1i echo LEAK-TOP' $IMG_HOME/.bashrc && head -1 $IMG_HOME/.bashrc | grep -qx 'echo LEAK-TOP'"
# (s7) an image ENV points gpg at a directory only the entrypoint creates (the old GNUPGHOME).
printf 'FROM %s\nENV GNUPGHOME=/run/docker-ubuntu/gnupg\n' "$BASE_IMG" | docker build -q --network none -t "${tag_prefix}-s7-gnupghome-env" - >/dev/null
# (s8) ~/.gitconfig includes a /dev/shm runtime config directly (the pre-fix form):
# a peer sharing the IPC namespace plants core.fsmonitor there.
mkimg s8-shm-include "$BASE_IMG" "printf '\\tpath = /dev/shm/docker-ubuntu/gitconfig\\n' >> $IMG_HOME/.gitconfig && grep -q 'path = /dev/shm/docker-ubuntu/gitconfig' $IMG_HOME/.gitconfig"
mkimg s5-sign-no-gpgsign "$BASE_IMG" "sudo sed -i '/gpg.ssh.allowedSignersFile/{n;d}' $IMG_HOME/scripts/setup-credentials.sh && ! grep -A1 'gpg.ssh.allowedSignersFile' $IMG_HOME/scripts/setup-credentials.sh | grep -q 'commit.gpgsign'"
# --- /run/docker-ubuntu runtime legs (one defect each).
SETUP=$IMG_HOME/scripts/setup-credentials.sh
# (s9) git's gpg.program (gpg-rt) is gone: a commit from `docker exec` cannot sign.
mkimg s9-no-gpg-rt "$BASE_IMG" "rm -f $IMG_HOME/scripts/gpg-rt && test ! -e $IMG_HOME/scripts/gpg-rt"
# (s10) setup never takes the refuse arm of its gate: a default (root, 1777) tmpfs
# gets keys written into it, a foreign-uid one gets the runtime pointer.
mkimg s10-no-gate "$BASE_IMG" "sudo sed -i 's/^if \\[ -n \"\\\$rt_why\" \\]; then\$/if false; then/' $SETUP && grep -qx 'if false; then' $SETUP"
# (s11) ~/.ssh/config looks for keys in /dev/shm again (a peer can plant one there).
mkimg s11-ssh-shm "$BASE_IMG" "sed -i 's|/run/docker-ubuntu/ssh/|/dev/shm/docker-ubuntu/ssh/|' $IMG_HOME/.ssh/config && grep -q 'IdentityFile /dev/shm/' $IMG_HOME/.ssh/config"
# (s12) the throwaway key is reused: without the rm, ssh-keygen keeps the old key
# (its overwrite prompt reads EOF), so a second setup run prints the same key.
mkimg s12-key-reuse "$BASE_IMG" "sudo sed -i '/^    rm -f \"\\\$RT\\/ssh\\/id_ed25519\" /d' $SETUP && ! grep -q 'rm -f \"\\\$RT/ssh/id_ed25519\" ' $SETUP"
# (s13) the bare arm writes the identity under /run instead of ~/.gitconfig.d/identity.
mkimg s13-identity-in-run "$BASE_IMG" "sudo sed -i 's|^IDENTITY_FILE=\"\\\$INCLUDES_DIR/identity\" |IDENTITY_FILE=/run/docker-ubuntu/identity |' $SETUP && grep -q '^IDENTITY_FILE=/run/docker-ubuntu/identity ' $SETUP"
# (s14) setup also leaves a copy of the SSH keys in /dev/shm (a same-uid IPC peer reads it).
mkimg s14-shm-copy "$BASE_IMG" "sudo sed -i 's|^chmod 600 \"\\\$GITCFG\" 2>/dev/null\$|cp -r \"\\\$RT/ssh\" /dev/shm/leak; chmod 600 \"\\\$GITCFG\" 2>/dev/null|' $SETUP && grep -q '^cp -r .* /dev/shm/leak;' $SETUP"
# (s15) the gate's mountpoint and FSTYPE arms are gone: a user-owned 0700
# /run/docker-ubuntu that is a named volume or a plain dir in a derived image's
# layer passes, and the keys persist there (refuse legs rt-volume / rt-layer).
mkimg s15-no-mount-check "$BASE_IMG" "sudo sed -i -E 's/^elif .*; then (rt_why=\"is not (mounted|a tmpfs)\")\$/elif false; then \\1/' $SETUP && [ \"\$(grep -cE '^elif false; then rt_why=\"is not (mounted|a tmpfs)\"\$' $SETUP)\" = 2 ]"
# (s16) the --tmpfs hint prints on every bare start, also with no input offered.
mkimg s16-noisy-bare "$BASE_IMG" "sudo sed -i 's/^    if \\[ \"\\\$offered\" -eq 1 \\]; then\$/    if true; then/' $SETUP && grep -qx '    if true; then' $SETUP"

# --- check-public-image.sh (called directly): each planted credential must fail it.
PUBLIC="$here/check-public-image.sh"
printf 'FROM %s\nENV GIT_AUTHOR_EMAIL=x@y\n' "$BASE_IMG" | docker build -q --network none -t "${tag_prefix}-pi-env-email" - >/dev/null
printf 'FROM %s\nENV GH_TOKEN=notarealtoken\n' "$BASE_IMG" | docker build -q --network none -t "${tag_prefix}-pi-env-token" - >/dev/null
mkimg pi-gh-hosts    "$BASE_IMG" "mkdir -p $IMG_HOME/.config/gh && printf 'github.com:\\n  oauth_token: notarealtoken\\n' > $IMG_HOME/.config/gh/hosts.yml"
mkimg pi-root-key    "$BASE_IMG" "sudo mkdir -p /root/.ssh && sudo touch /root/.ssh/id_ed25519"
mkimg pi-other-key   "$BASE_IMG" "touch $IMG_HOME/.ssh/github_key"
mkimg pi-docker-auth "$BASE_IMG" "mkdir -p $IMG_HOME/.docker && printf '{\"auths\": {\"ghcr.io\": {\"auth\": \"bm90OnJlYWw=\"}}}' > $IMG_HOME/.docker/config.json"
mkimg pi-shadow      "$BASE_IMG" "printf 'user:notarealpassword\\n' | sudo chpasswd"
mkimg pi-signing     "$BASE_IMG" "git config --global commit.gpgsign true"
printf 'FROM %s\nENV GOPRIVATE=github.com/someorg\n' "$BASE_IMG" | docker build -q --network none -t "${tag_prefix}-pi-env-goprivate" - >/dev/null
printf 'FROM %s\nENV GH_TOKEN="quoted-value"\n' "$BASE_IMG" | docker build -q --network none -t "${tag_prefix}-pi-env-quoted" - >/dev/null
mkimg pi-go-env-w    "$BASE_IMG" "mkdir -p $IMG_HOME/.config/go && printf 'GOPRIVATE=github.com/someorg\\n' > $IMG_HOME/.config/go/env"
mkimg pi-root-ident  "$BASE_IMG" "printf '[user]\\n\\temail = someone@example.org\\n' | sudo tee /root/.gitconfig >/dev/null"
mkimg pi-system-ident "$BASE_IMG" "printf '[user]\\n\\tname = Some Person\\n' | sudo tee /etc/gitconfig >/dev/null"
mkimg pi-dotfile-token "$BASE_IMG" "mkdir -p $IMG_HOME/.bashrc.d && printf 'export GITHUB_TOKEN=abcdef\\n' > $IMG_HOME/.bashrc.d/extra.sh"
mkimg pi-skel-email  "$BASE_IMG" "printf '# owner someone@example.org\\n' | sudo tee -a /etc/skel/.profile >/dev/null"
# Round-2 cases: one planted credential form each. Token-shaped values are random,
# generated now, so no token-shaped literal lives in the repo.
R_GHP="ghp_$(rnd_hex 18)"; R_NPM="npm_$(rnd_hex 18)"; R_PW="$(rnd_hex 16)"
mkenv() { printf 'FROM %s\n%s\n' "$2" "$3" | docker build -q --network none -t "${tag_prefix}-$1" - >/dev/null; }
mkenv pi-env-ghp        "$BASE_IMG" "ENV BUILD_NOTE=$R_GHP"
mkenv pi-env-aws        "$BASE_IMG" "ENV AWS_SECRET_ACCESS_KEY=$(rnd_hex 20)"
mkenv pi-env-git-author "$BASE_IMG" "ENV GIT_AUTHOR_NAME=Some-Person"
mkimg pi-dotfile-ghp    "$BASE_IMG" "mkdir -p $IMG_HOME/.config && printf 'note %s\\n' $R_GHP > $IMG_HOME/.config/notes.txt"
mkimg pi-netrc          "$BASE_IMG" "printf 'machine github.com login x password %s\\n' $R_PW > $IMG_HOME/.netrc"
mkimg pi-git-creds      "$BASE_IMG" "printf 'https://x:%s@example.org\\n' $R_PW > $IMG_HOME/.git-credentials"
mkimg pi-npmrc          "$BASE_IMG" "printf '//registry.npmjs.org/:_authToken=%s\\n' $R_NPM > $IMG_HOME/.npmrc"
mkimg pi-m2-password    "$BASE_IMG" "mkdir -p $IMG_HOME/.m2 && printf '<settings><servers><server><id>x</id><password>%s</password></server></servers></settings>\\n' $R_PW > $IMG_HOME/.m2/settings.xml"
mkimg pi-gnupg-key      "$BASE_IMG" "mkdir -p $IMG_HOME/.gnupg/private-keys-v1.d && touch $IMG_HOME/.gnupg/private-keys-v1.d/$(rnd_upper 20).key"
mkimg pi-insteadof      "$BASE_IMG" "git config --global url.https://mirror.example.org/.insteadOf https://github.com/ && git config --global --get-regexp insteadof"
mkimg pi-extraheader    "$BASE_IMG" "git config --global http.https://github.com/.extraheader 'AUTHORIZATION: basic $R_PW' && git config --global --get-regexp extraheader >/dev/null"
# includeIf gitdir:~/ only applies inside a repo under $HOME; the included file lives
# outside every content-scan path, and the email is assembled at build time (no
# email in the image history), so only the in-repo git probe can see it (measured:
# the pre-round-2 check-public-image.sh PASSES this image).
mkimg pi-includeif      "$BASE_IMG" "sudo mkdir -p /opt/probe-inc && printf '[user]\\n\\temail = someone%sexample.org\\n' @ | sudo tee /opt/probe-inc/gitconfig >/dev/null && printf '[includeIf \"gitdir:~/\"]\\n\\tpath = /opt/probe-inc/gitconfig\\n' >> $IMG_HOME/.gitconfig"
mkimg pi-containers-auth "$BASE_IMG" "mkdir -p $IMG_HOME/.config/containers && printf '{\"auths\": {}}\\n' > $IMG_HOME/.config/containers/auth.json"
# A PEM private key under /etc fails at any path: there is no allowlist (the path is
# the one Ubuntu's ssl-cert package would generate, so an image that pulls it in fails).
mkimg pi-etc-pem        "$BASE_IMG" "sudo openssl genpkey -algorithm ed25519 -out /etc/ssl/private/ssl-cert-snakeoil.key"
# The Go caches must hold nothing (the PEM and content scans skip files >= 64k,
# binaries and deep paths there), so any entry in one fails the Go cache check. Keys
# are generated now (no header literal in the repo). What the go image ships must
# pass: an empty ~/go/pkg/mod (a volume mount point) and a go-build dir holding only
# the README and trim.txt markers `go clean -cache` writes back.
mkimg pi-gomod-pem      "$BASE_IMG" "d=$IMG_HOME/go/pkg/mod/example.org/probe@v1.0.0/testdata && mkdir -p \$d && openssl genpkey -algorithm ed25519 -out \$d/key.pem && grep -q 'PRIVATE KEY' \$d/key.pem"
mkimg pi-gobuild-cache  "$BASE_IMG" "mkdir -p $IMG_HOME/.cache/go-build/ab && printf 'x\\n' > $IMG_HOME/.cache/go-build/ab/ab00-d && test -s $IMG_HOME/.cache/go-build/ab/ab00-d"
mkimg pi-gomod-empty    "$BASE_IMG" "mkdir -p $IMG_HOME/go/pkg/mod $IMG_HOME/go/bin $IMG_HOME/.cache/go-build && printf 'cache\\n' > $IMG_HOME/.cache/go-build/README && printf '1700000000' > $IMG_HOME/.cache/go-build/trim.txt && test -d $IMG_HOME/go/pkg/mod"
# ~/.cache and ~/go/pkg are not pruned from the PEM scan: a key anywhere under them
# (outside the two Go cache dirs the Go cache check covers) must fail it.
mkimg pi-cache-pem      "$BASE_IMG" "mkdir -p $IMG_HOME/.cache/probe $IMG_HOME/go/pkg/sumdb/probe && openssl genpkey -algorithm ed25519 -out $IMG_HOME/.cache/probe/key.pem && cp $IMG_HOME/.cache/probe/key.pem $IMG_HOME/go/pkg/sumdb/probe/key.pem && grep -q 'PRIVATE KEY' $IMG_HOME/go/pkg/sumdb/probe/key.pem"
# The two go-build markers are allowed only in their measured shape: a README holding
# a key, or a trim.txt that is not one line of digits, fails the Go cache check.
mkimg pi-gobuild-marker "$BASE_IMG" "mkdir -p $IMG_HOME/.cache/go-build && openssl genpkey -algorithm ed25519 -out $IMG_HOME/.cache/go-build/README && printf 'abc\\n' > $IMG_HOME/.cache/go-build/trim.txt && grep -q 'PRIVATE KEY' $IMG_HOME/.cache/go-build/README"
# A cache location the image user's go env names (a fake go here: base has none) is
# checked like the default ones.
mkimg pi-goenv-cache    "$BASE_IMG" "printf '#!/bin/sh\\necho /opt/gm\\necho /opt/gc\\n' | sudo tee /usr/local/bin/go >/dev/null && sudo chmod 755 /usr/local/bin/go && sudo mkdir -p /opt/gc/ab && printf 'x\\n' | sudo tee /opt/gc/ab/ab00-d >/dev/null && go env GOMODCACHE GOCACHE | tail -1 | grep -qx /opt/gc"
# A go whose stderr carries a warning (real go 1.27.5 prints one when /tmp holds a
# go.mod; the probe runs in /tmp) and whose stdout is the default paths must PASS:
# stderr is not part of the answer.
mkimg pi-goenv-stderr   "$BASE_IMG" "printf '#!/bin/sh\\necho go: warning: ignoring go.mod in system temp root /tmp >&2\\necho %s\\necho %s\\n' $IMG_HOME/go/pkg/mod $IMG_HOME/.cache/go-build | sudo tee /usr/local/bin/go >/dev/null && sudo chmod 755 /usr/local/bin/go && go env 2>&1 >/dev/null | grep -q '^go: warning'"
# A go that never exits must fail the probe within its time limit (the limit runs
# inside the container) and leave no container behind.
mkimg pi-goenv-hang     "$BASE_IMG" "printf '#!/bin/sh\\nsleep 3600\\n' | sudo tee /usr/local/bin/go >/dev/null && sudo chmod 755 /usr/local/bin/go && test -x /usr/local/bin/go"
# A go found only through the entrypoint (in a directory only `mise activate` puts on
# PATH, not the image ENV's) must fail: both modes have to agree.
mkimg pi-goenv-oneside  "$BASE_IMG" "d=\$(ls -d $INSTALLS/yq/*/ | head -1) && printf '#!/bin/sh\\necho %s\\necho %s\\n' $IMG_HOME/go/pkg/mod $IMG_HOME/.cache/go-build > \${d}go && chmod 755 \${d}go && ! command -v go"
goenv_hang() {  # goenv_hang IMAGE: the check with a 3 s go env limit, then a leftover-container count
  local rc=0 left
  PUBLIC_IMAGE_GOENV_TIMEOUT=3 "$PUBLIC" "$1" || rc=$?
  left="$(docker ps -aq --filter "ancestor=$1" || echo docker-ps-failed)"
  echo "leftover-containers=$(grep -c . <<< "$left" || true)"
  if [ -n "$left" ]; then xargs -r docker rm -f <<< "$left" >/dev/null 2>&1 || true; fi
  return "$rc"
}
# No /home/* at all (and WORKDIR / so docker does not re-create it): only /root's two
# Go cache paths are checked, below the floor of 4.
mkenv pi-no-home        "$BASE_IMG" "RUN sudo rm -rf $IMG_HOME"$'\n'"WORKDIR /"
mkimg pi-ssh-host-key   "$BASE_IMG" "sudo ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key"
# Round-3 cases: names the PWD/PASSPHRASE/_PASS rules and SECRET_VARS must catch, a
# PGP private key (armored, generated now in a throwaway GNUPGHOME, so the header is
# never a literal in the repo), and SSH_AUTH_SOCK outside the one allowlisted file.
mkenv pi-env-root-pwd   "$BASE_IMG" "ENV ROOT_PWD=$(rnd_hex 12)"
mkenv pi-env-gpg-pass   "$BASE_IMG" "ENV GPG_PASSPHRASE=$(rnd_hex 12)"
mkenv pi-env-db-pass    "$BASE_IMG" "ENV DB_PASS=$(rnd_hex 12)"
mkimg pi-pgp-key        "$BASE_IMG" "g=\$(mktemp -d) && gpg --homedir \$g --batch --pinentry-mode loopback --passphrase '' --quick-gen-key probe-signing ed25519 sign never 2>/dev/null && gpg --homedir \$g --batch --pinentry-mode loopback --passphrase '' --armor --export-secret-keys > $IMG_HOME/signing.asc && rm -rf \$g && grep -q 'PRIVATE KEY BLOCK' $IMG_HOME/signing.asc"
mkimg pi-sock-elsewhere "$BASE_IMG" "mkdir -p $IMG_HOME/.bashrc.d && printf 'SSH_AUTH_SOCK=%s\\n' $(rnd_hex 8) > $IMG_HOME/.bashrc.d/x.sh"
mkenv pi-env-pwd        "$BASE_IMG" "ENV PWD=/somewhere"
# The (f)/(q) copies of check-public-image.sh read SECRET_VARS from ../Makefile:
# give them the repo's Makefile at $tmp/Makefile (= $tmp/scripts/.. = $tmp/noi/..).
cp "$repo/Makefile" "$tmp/Makefile"
# --secrets: a fake trivy at the wrong version must be refused (always runs); the real
# Trivy secret scan runs only when the trivy on PATH is the CI-pinned version.
TRIVY_PIN="$(sed -nE 's/^[[:space:]]+TRIVY_CLI_VERSION:[[:space:]]*v?([0-9][0-9.]*)[[:space:]]*(#.*)?$/\1/p' "$repo/.github/workflows/main.yml" | head -1 || true)"
[ -n "$TRIVY_PIN" ] || { echo "ERROR (harness): no TRIVY_CLI_VERSION in $repo/.github/workflows/main.yml" >&2; exit 2; }
mkdir -p "$tmp/fakebin"
printf '#!/bin/sh\necho "Version: 0.0.1"\n' > "$tmp/fakebin/trivy"; chmod +x "$tmp/fakebin/trivy"
TRIVY_HAVE=""
if command -v trivy >/dev/null 2>&1; then
  TRIVY_HAVE="$(trivy --version 2>/dev/null | sed -nE 's/^Version:[[:space:]]*v?([0-9][0-9.]*).*/\1/p' | head -1 || true)"
fi
if [ "$TRIVY_HAVE" = "$TRIVY_PIN" ]; then
  mkimg pi-trivy-secret "$BASE_IMG" "sudo mkdir -p /opt/probe && printf 'note %s\\n' $R_GHP | sudo tee /opt/probe/notes.txt >/dev/null"
fi

# --- variant build guard: a base without DEV_* must fail the variant BUILD.
printf 'FROM %s\nENV DEV_USER= DEV_UID= DEV_GID=\n' "$BASE_IMG" | docker build -q --network none -t "${tag_prefix}-old-base:x" - >/dev/null
build_variant_on_old_base() {
  docker build --network none --build-arg BASE_IMAGE="${tag_prefix}-old-base" --build-arg UBUNTU_VERSION=x \
    -t "${tag_prefix}-variant-on-old-base" "$repo/java"
}

expect healthy-base     pass 'SMOKE RESULT: PASS'                  "$SMOKE" "$BASE_IMG" "$BASE_TOML"
expect a-yq-missing     fail 'FAIL yq rc=[1-9][0-9]*'              "$SMOKE" "${tag_prefix}-yq-missing" "$BASE_TOML"
expect b-helm-near-ver  fail "FAIL helm: want ${HELM_RE} in: v${HELM_RE}0" "$SMOKE" "${tag_prefix}-helm-near-ver" "$BASE_TOML"
expect c-helm-9.9.9     fail "FAIL helm: want ${HELM_RE} in: v9\\.9\\.9"  "$SMOKE" "${tag_prefix}-helm-wrong-ver" "$BASE_TOML"
expect d-unmapped-tool  fail 'FAIL terraform: no smoke check mapped' "$SMOKE" "${tag_prefix}-unmapped-tool" "$BASE_TOML"
expect e-java-no-layer  fail "checked=${N_BASE}<MIN_TOOLS=${N_JAVA}"             "$SMOKE" "${tag_prefix}-java-no-layer" "$BASE_TOML" "$JAVA_TOML"
expect g-java-local-cfg fail "\\): \\[cwd=/tmp\\] [^[]*checked=${N_BASE}<MIN_TOOLS=${N_JAVA}\$"             "$SMOKE" "${tag_prefix}-java-local-cfg" "$BASE_TOML" "$JAVA_TOML"
expect h-yq-empty-ver   fail "FAIL yq: empty version from mise ls \\('\\+x'\\)" "$SMOKE" "${tag_prefix}-yq-empty-ver" "$BASE_TOML"
expect i-home-shadow    fail '\): \[cwd=WORKDIR\] docker-rc= &&& leg=WORKDIR:^FAIL yq'     "$SMOKE" "${tag_prefix}-home-shadow" "$BASE_TOML"
expect j-overlap-pin    fail 'tool pinned in more than one manifest: yq' "$SMOKE" "$JAVA_IMG" "$BASE_TOML" "$tmp/java-overlap.toml"
expect healthy-dotnet   pass 'SMOKE RESULT: PASS .*dotnet-app'     "$SMOKE" "$DOTNET_IMG" "$BASE_TOML" "$DOTNET_TOML"
expect k-dn-global-json fail "FAIL dotnet default: want ${DOTNET_RE}, got: " "$SMOKE" "${tag_prefix}-dn-global-json" "$BASE_TOML" "$DOTNET_TOML"
expect l-dn-sdk-gone    fail "FAIL dotnet: want ${DOTNET_RE} in" "$SMOKE" "${tag_prefix}-dn-sdk-gone" "$BASE_TOML" "$DOTNET_TOML"
expect m-dn-no-root     fail "\\): \\[dotnet-app\\] rc=[1-9][0-9]* ok=0/${DOTNET_N} &&& FAIL dotnet sdk .*(install \\.NET|DOTNET_ROOT)" "$SMOKE" "${tag_prefix}-dn-no-root" "$BASE_TOML" "$DOTNET_TOML"
# (n) no ICU breaks managed dotnet in EVERY leg: the cwd legs' DEFAULT check aborts
# with the ICU message (the app leg's 300-byte error tail shows only a stack trace).
expect n-dn-no-icu      fail "\\): \\[cwd=/tmp\\] docker-rc=[1-9] &&& \\[dotnet-app\\] rc=[1-9][0-9]* ok=0/${DOTNET_N} &&& leg=WORKDIR:FAIL dotnet default rc=[0-9]+: .*find a valid ICU package" "$SMOKE" "${tag_prefix}-dn-no-icu" "$BASE_TOML" "$DOTNET_TOML"
expect o-dn-stale-line  fail 'FAIL dotnet versions: image has \['  "$SMOKE" "$DOTNET_IMG" "$BASE_TOML" "$tmp/dotnet-one-line.toml"
expect p-dn-low-sdk-broken fail "\\): \\[dotnet-app\\] rc=1 ok=$((DOTNET_N - 1))/${DOTNET_N}" "$SMOKE" "${tag_prefix}-dn-low-sdk-broken" "$BASE_TOML" "$DOTNET_TOML"
expect q-dn-app-no-i     fail "\\[dotnet-app\\] rc=0 ok=0/${DOTNET_N}"        "$tmp/noi/smoke-image.sh" "$DOTNET_IMG" "$BASE_TOML" "$DOTNET_TOML"
expect f-verdict-gone   fail 'last-line-not-SMOKE-PASS no-checked-line' "$tmp/scripts/smoke-image.sh" "$BASE_IMG" "$BASE_TOML"
expect s1-no-activate   fail '\[shell\].* interactive:MS=bash'         "$SMOKE" "${tag_prefix}-s1-no-activate" "$BASE_TOML"
expect s2-vendor-hidden fail '\[shell\].* excludes-hide-vendor:\[VENDOR_RC=0\]' "$SMOKE" "${tag_prefix}-s2-vendor-hidden" "$BASE_TOML"
expect s3-old-entry     fail '\[shell\].* entrypoint-as-uid-0'         "$SMOKE" "${tag_prefix}-s3-old-entry" "$BASE_TOML"
expect s4-sign-skipped  fail '\[shell\].* sign-commits-no-key-printed'    "$SMOKE" "${tag_prefix}-s4-sign-skipped" "$BASE_TOML"
expect s6-bashrc-leak   fail '\[shell\].* noninteractive-output:\[LEAK-TOP' "$SMOKE" "${tag_prefix}-s6-bashrc-leak" "$BASE_TOML"
expect s7-gnupghome-env fail '\[shell\].* gpg-as-root:.* gpg-no-entrypoint:' "$SMOKE" "${tag_prefix}-s7-gnupghome-env" "$BASE_TOML"
expect s8-shm-include   fail '\[shell\].* shared-shm-config-read:\[FSMON=fired' "$SMOKE" "${tag_prefix}-s8-shm-include" "$BASE_TOML"
expect s5-sign-no-gpgsign fail '\[shell\].* sign-commits-not-signed:\[SIG=N' "$SMOKE" "${tag_prefix}-s5-sign-no-gpgsign" "$BASE_TOML"
expect s9-no-gpg-rt     fail '\[shell\].* gpg-exec-not-signed:\[SIG=N\]' "$SMOKE" "${tag_prefix}-s9-no-gpg-rt" "$BASE_TOML"
expect s10-no-gate      fail '\[shell\].* tmpfs-foreign-uid-pointer:\[PTR=present\].* tmpfs-default-1777-written:\[RTFILES=[1-9]' "$SMOKE" "${tag_prefix}-s10-no-gate" "$BASE_TOML"
expect s11-ssh-shm      fail '\[shell\].* shm-ssh-identityfile:\[SSHID=[1-9]' "$SMOKE" "${tag_prefix}-s11-ssh-shm" "$BASE_TOML"
expect s12-key-reuse    fail '\[shell\].* rerun-key-reused:\[SHA256:' "$SMOKE" "${tag_prefix}-s12-key-reuse" "$BASE_TOML"
expect s13-identity-in-run fail '\[shell\].* bare-identity:\[EMAIL=user@test\.com\| &&& tmpfs-default-1777-identity:\[EMAIL=user@test\.com\] &&& tmpfs-foreign-uid-identity:\[EMAIL=user@test\.com\]' "$SMOKE" "${tag_prefix}-s13-identity-in-run" "$BASE_TOML"
expect s14-shm-copy     fail '\[shell\].* peer-same-uid-sees-victim-files:\[PEERSHM=[1-9]' "$SMOKE" "${tag_prefix}-s14-shm-copy" "$BASE_TOML"
expect s15-no-mount-check fail '\[shell\].* rt-volume-written:\[RTFILES=[1-9].* rt-volume-pointer:\[PTR=present\].* rt-layer-written:\[RTFILES=[1-9].* rt-layer-pointer:\[PTR=present\]' "$SMOKE" "${tag_prefix}-s15-no-mount-check" "$BASE_TOML"
expect s16-noisy-bare   fail '\[shell\].* bare-noinput-stderr:\[[1-9][0-9]* bytes: setup-credentials: /run/docker-ubuntu is not mounted' "$SMOKE" "${tag_prefix}-s16-noisy-bare" "$BASE_TOML"
expect pi-healthy       pass 'PUBLIC-IMAGE: PASS'                        "$PUBLIC" "$BASE_IMG"
expect pi-env-email     fail 'email\(s\) in image history/env/labels: x@y' "$PUBLIC" "${tag_prefix}-pi-env-email"
expect pi-env-token     fail 'secret, token or identity variable has a value' "$PUBLIC" "${tag_prefix}-pi-env-token"
expect pi-gh-hosts      fail "credential files baked.*${IMG_HOME_RE}/\.config/gh/hosts\.yml" "$PUBLIC" "${tag_prefix}-pi-gh-hosts"
expect pi-root-key      fail 'credential files baked.*/root/\.ssh/id_ed25519' "$PUBLIC" "${tag_prefix}-pi-root-key"
expect pi-other-key     fail "credential files baked.*${IMG_HOME_RE}/\.ssh/github_key" "$PUBLIC" "${tag_prefix}-pi-other-key"
expect pi-docker-auth   fail 'credential files baked.*config\.json \(auths\)' "$PUBLIC" "${tag_prefix}-pi-docker-auth"
expect pi-shadow        fail 'usable password hash \(not locked\): user'   "$PUBLIC" "${tag_prefix}-pi-shadow"
expect pi-signing       fail 'image git config sets identity/signing'    "$PUBLIC" "${tag_prefix}-pi-signing"
expect pi-env-goprivate fail 'secret, token or identity variable has a value' "$PUBLIC" "${tag_prefix}-pi-env-goprivate"
expect pi-env-quoted    fail 'secret, token or identity variable has a value' "$PUBLIC" "${tag_prefix}-pi-env-quoted"
expect pi-go-env-w      fail 'credential files baked.*\.config/go/env \(GOPRIVATE\)' "$PUBLIC" "${tag_prefix}-pi-go-env-w"
expect pi-root-ident    fail 'git config sets identity.*user\.email=someone@example\.org' "$PUBLIC" "${tag_prefix}-pi-root-ident"
expect pi-system-ident  fail 'git config sets identity.*user\.name=Some Person' "$PUBLIC" "${tag_prefix}-pi-system-ident"
expect pi-dotfile-token fail "config file contents: credential-assignment ${IMG_HOME_RE}/\.bashrc\.d/extra\.sh" "$PUBLIC" "${tag_prefix}-pi-dotfile-token"
expect pi-skel-email    fail 'config file contents: email /etc/skel/\.profile:someone@example\.org' "$PUBLIC" "${tag_prefix}-pi-skel-email"
expect pi-env-ghp       fail 'a token-shaped string is in image history/env/labels' "$PUBLIC" "${tag_prefix}-pi-env-ghp"
expect pi-env-aws       fail 'variable has a value in image history/env/labels: AWS_SECRET_ACCESS_KEY' "$PUBLIC" "${tag_prefix}-pi-env-aws"
expect pi-env-git-author fail 'git author identity is not the placeholder \(2 probes\): AUTHOR=Some-Person' "$PUBLIC" "${tag_prefix}-pi-env-git-author"
expect pi-dotfile-ghp   fail "config file contents: token-shaped ${IMG_HOME_RE}/\.config/notes\.txt" "$PUBLIC" "${tag_prefix}-pi-dotfile-ghp"
expect pi-netrc         fail "credential files baked.*${IMG_HOME_RE}/\.netrc" "$PUBLIC" "${tag_prefix}-pi-netrc"
expect pi-git-creds     fail "credential files baked.*${IMG_HOME_RE}/\.git-credentials" "$PUBLIC" "${tag_prefix}-pi-git-creds"
expect pi-npmrc         fail "credential files baked.*${IMG_HOME_RE}/\.npmrc \(token\)" "$PUBLIC" "${tag_prefix}-pi-npmrc"
expect pi-m2-password   fail "credential files baked.*${IMG_HOME_RE}/\.m2/settings\.xml \(password\)" "$PUBLIC" "${tag_prefix}-pi-m2-password"
expect pi-gnupg-key     fail "credential files baked.*${IMG_HOME_RE}/\.gnupg/private-keys-v1\.d/[0-9A-F]+\.key" "$PUBLIC" "${tag_prefix}-pi-gnupg-key"
expect pi-insteadof     fail 'git config sets.*url\.https://mirror\.example\.org/\.insteadof=https://github\.com/' "$PUBLIC" "${tag_prefix}-pi-insteadof"
expect pi-extraheader   fail 'git config sets.*http\.https://github\.com/\.extraheader=AUTHORIZATION' "$PUBLIC" "${tag_prefix}-pi-extraheader"
expect pi-includeif     fail 'git config sets.*/opt/probe-inc/gitconfig.user\.email=someone@example\.org' "$PUBLIC" "${tag_prefix}-pi-includeif"
expect pi-containers-auth fail "credential files baked.*${IMG_HOME_RE}/\.config/containers/auth\.json" "$PUBLIC" "${tag_prefix}-pi-containers-auth"
expect pi-etc-pem       fail 'PEM private key\(s\) in the image: /etc/ssl/private/ssl-cert-snakeoil\.key' "$PUBLIC" "${tag_prefix}-pi-etc-pem"
expect pi-gomod-pem     fail "Go module/build cache content in the image .*${IMG_HOME_RE}/go/pkg/mod \\([1-9][0-9]* entries" "$PUBLIC" "${tag_prefix}-pi-gomod-pem"
expect pi-gobuild-cache fail "Go module/build cache content in the image .*${IMG_HOME_RE}/\\.cache/go-build \\([1-9][0-9]* entries" "$PUBLIC" "${tag_prefix}-pi-gobuild-cache"
# positive control: an empty ~/go/pkg/mod (as the go image ships it) passes, and is seen
expect pi-gomod-empty-ok pass 'PUBLIC-IMAGE: PASS &&& go cache check \([^)]*\): [1-9][0-9]* default path\(s\) checked .*, [1-9][0-9]* present' "$PUBLIC" "${tag_prefix}-pi-gomod-empty"
expect pi-cache-pem     fail "PEM private key\\(s\\) in the image: .*${IMG_HOME_RE}/\\.cache/probe/key\\.pem &&& PEM private key\\(s\\) in the image: .*${IMG_HOME_RE}/go/pkg/sumdb/probe/key\\.pem" "$PUBLIC" "${tag_prefix}-pi-cache-pem"
expect pi-gobuild-marker fail "${IMG_HOME_RE}/\\.cache/go-build/README \\(a go marker holding a private-key or token header\\) &&& ${IMG_HOME_RE}/\\.cache/go-build/trim\\.txt \\(a go marker that is not one line of digits\\)" "$PUBLIC" "${tag_prefix}-pi-gobuild-marker"
expect pi-goenv-cache   fail 'go cache check \([^)]*\): [0-9]+ default path\(s\) checked .* \+ 2 from go env &&& Go module/build cache content in the image .*/opt/gc \([1-9][0-9]* entries' "$PUBLIC" "${tag_prefix}-pi-goenv-cache"
expect pi-goenv-stderr-ok pass "PUBLIC-IMAGE: PASS &&& go env probe \\([^)]*\\): entrypoint:ok,bypass:ok; GOMODCACHE=${IMG_HOME_RE}/go/pkg/mod GOCACHE=${IMG_HOME_RE}/\\.cache/go-build\$ &&& \\+ 0 from go env" "$PUBLIC" "${tag_prefix}-pi-goenv-stderr"
expect pi-goenv-hang    fail 'the go env probe \(entrypoint\) failed: failed: timed out after 3s \(rc=124\) &&& the go env probe \(bypass\) failed: failed: timed out after 3s \(rc=124\) &&& ^leftover-containers=0$' goenv_hang "${tag_prefix}-pi-goenv-hang"
expect pi-goenv-oneside fail 'go is found through the entrypoint or without it, not both \(entrypoint:ok,bypass:absent\)' "$PUBLIC" "${tag_prefix}-pi-goenv-oneside"
expect pi-no-home       fail 'the Go cache check examined too few paths \(2 < 4' "$PUBLIC" "${tag_prefix}-pi-no-home"
expect pi-ssh-host-key  fail 'credential files baked.*/etc/ssh/ssh_host_ed25519_key' "$PUBLIC" "${tag_prefix}-pi-ssh-host-key"
expect pi-env-root-pwd   fail 'variable has a value in image history/env/labels: .*ROOT_PWD' "$PUBLIC" "${tag_prefix}-pi-env-root-pwd"
expect pi-env-gpg-pass   fail 'variable has a value in image history/env/labels: .*GPG_PASSPHRASE' "$PUBLIC" "${tag_prefix}-pi-env-gpg-pass"
expect pi-env-db-pass    fail 'variable has a value in image history/env/labels: .*DB_PASS' "$PUBLIC" "${tag_prefix}-pi-env-db-pass"
expect pi-pgp-key        fail "PEM private key\\(s\\) in the image: .*${IMG_HOME_RE}/signing\\.asc" "$PUBLIC" "${tag_prefix}-pi-pgp-key"
expect pi-sock-elsewhere fail "config file contents: credential-assignment ${IMG_HOME_RE}/\\.bashrc\\.d/x\\.sh:SSH_AUTH_SOCK" "$PUBLIC" "${tag_prefix}-pi-sock-elsewhere"
# positive control: the shell's PWD in ENV is excluded by name, with its reason printed
expect pi-env-pwd-ok     pass 'PUBLIC-IMAGE: PASS &&& allowed \(meta\): PWD - the shell' "$PUBLIC" "${tag_prefix}-pi-env-pwd"
expect pi-trivy-version fail "--secrets: trivy on PATH is version 0\.0\.1, but TRIVY_CLI_VERSION pins ${TRIVY_PIN//./\\.}" \
  env PATH="$tmp/fakebin:$PATH" "$PUBLIC" --secrets "$BASE_IMG"
if [ "$TRIVY_HAVE" = "$TRIVY_PIN" ]; then
  expect pi-trivy-secret fail 'trivy found secrets in the image layers or config' "$PUBLIC" --secrets "${tag_prefix}-pi-trivy-secret"
else
  skip pi-trivy-secret "trivy on PATH is ${TRIVY_HAVE:-absent}, CI pins $TRIVY_PIN: the real --secrets scan cannot run here"
fi
expect v-old-base-build fail 'base image lacks DEV_USER/DEV_UID/DEV_GID' build_variant_on_old_base

echo
echo "smoke-red results:"
printf '  %s\n' "${results[@]}"
if [ "$wrong" -ne 0 ]; then
  echo "SMOKE-RED: FAIL ($wrong case(s) did not behave as required)"; exit 1
fi
if [ "$skipped" -ne 0 ]; then
  # A skipped case proved nothing: never report it as a plain PASS.
  echo "SMOKE-RED: PASS WITH SKIPS ($(( ${#results[@]} - skipped )) cases run, $skipped skipped: $skipped_names)"
  if [ "${ALLOW_SKIP:-}" != 1 ]; then
    echo "SMOKE-RED: exiting non-zero because cases were skipped (set ALLOW_SKIP=1 to accept)"; exit 3
  fi
  exit 0
fi
echo "SMOKE-RED: PASS (${#results[@]} cases run, 0 skipped: every defect failed for its own reason, healthy passed)"
