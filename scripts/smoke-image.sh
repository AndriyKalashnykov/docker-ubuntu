#!/usr/bin/env bash
# Run every mise-pinned tool inside a built image and check it reports its pinned
# version. Usage: scripts/smoke-image.sh IMAGE MISE_TOML [MISE_TOML...]
#
# The tool floor (MIN_TOOLS) is the size of the UNION of [tools] entries across the
# given manifests, so a config layer that silently drops out of
# `mise ls --current` fails the check instead of shrinking it. A tool pinned at
# several versions (an array) counts once per version, as the inner check does.
#
# The container runs with --network none and MISE_NOT_FOUND_AUTO_INSTALL=false:
# with network, a mise shim whose install dir is missing re-downloads the tool and
# exits 0, so a broken image would pass. Offline, a missing tool fails.
#
# PASS requires all of: docker rc 0, last output line exactly `SMOKE-PASS`, and a
# `checked=N` line with N >= MIN_TOOLS. A truncated or swallowed verdict fails.
set -euo pipefail
[ "$#" -ge 2 ] || { echo "usage: $0 IMAGE MISE_TOML [MISE_TOML...]" >&2; exit 2; }
img="$1"; shift

if ! python3 -c 'import tomllib' 2>/dev/null; then
  echo "ERROR: python3 with tomllib (Python 3.11+) is required to read the mise manifests" >&2
  exit 2
fi
min_tools="$(python3 -c 'import sys, tomllib
keys = set()
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        for k, v in tomllib.load(fh).get("tools", {}).items():
            if isinstance(v, list):
                keys.update(f"{k}@{x}" for x in v)
            else:
                keys.add(k)
print(len(keys))' "$@")"
if ! [ "$min_tools" -ge 1 ] 2>/dev/null; then
  echo "ERROR: no [tools] entries found in: $* (MIN_TOOLS=$min_tools)" >&2
  exit 2
fi

img_id="$(docker image inspect --format '{{.Id}}' "$img")" || { echo "ERROR: image not found locally: $img" >&2; exit 2; }
echo "smoke: $img"
echo "smoke: image id $img_id (expect >= $min_tools tools from: $*)"

# A variant pins its tools in a GLOBAL conf.d fragment, and mise lets the base
# config.toml win over conf.d on a conflict. So a tool pinned in TWO manifests would
# silently ship the base version while every check below passed: refuse overlaps.
overlap="$(python3 -c 'import sys, tomllib
seen, dup = {}, []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        for k in tomllib.load(fh).get("tools", {}):
            if k in seen: dup.append(f"{k} ({seen[k]} + {f})")
            seen.setdefault(k, f)
print("; ".join(dup))' "$@")"
# Every tool pinned as a LIST (e.g. the dotnet SDK lines), for the in-image exact
# version-set check: "tool=v1 v2;tool2=...".
expect_multi="$(python3 -c 'import sys, tomllib
out = []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        for k, v in tomllib.load(fh).get("tools", {}).items():
            if isinstance(v, list): out.append(k + "=" + " ".join(map(str, v)))
print(";".join(out))' "$@")"

empty_lists="$(python3 -c 'import sys, tomllib
e = []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        e += [f"{k} ({f})" for k, v in tomllib.load(fh).get("tools", {}).items() if isinstance(v, list) and not v]
print("; ".join(e))' "$@")"
if [ -n "$empty_lists" ]; then
  echo "SMOKE RESULT: FAIL ($img): tool pinned as an EMPTY list (nothing to check): $empty_lists"
  exit 1
fi
if [ -n "$overlap" ]; then
  echo "SMOKE RESULT: FAIL ($img): tool pinned in more than one manifest: $overlap"
  exit 1
fi

# -i is load-bearing: without it `bash -s` reads no script and exits 0.
# Goes through the image's real ENTRYPOINT (entry.sh), as a user's shell does.
# Runs twice, and both must pass:
#   -w /tmp   OUTSIDE $HOME, as `docker run -w /workspace` does. mise reads a local
#             config only when the cwd is under it, so pins in ~/.mise.toml vanish here.
#   (default) the image WORKDIR ($HOME), where `make run-*` starts you; a config that
#             only shadows a tool from $HOME shows up here and not from /tmp.
fail=""; summary=""
for wd in /tmp ""; do
  label="${wd:-WORKDIR}"
  wd_args=(); [ -z "$wd" ] || wd_args=(-w "$wd")
  rc=0
  out="$(docker run --rm -i --network none "${wd_args[@]}" \
    -e MISE_NOT_FOUND_AUTO_INSTALL=false -e MIN_TOOLS="$min_tools" -e EXPECT_MULTI="$expect_multi" \
    "$img_id" bash -s < "$(dirname "$0")/smoke-in-image.sh" 2>&1)" || rc=$?
  echo "smoke: --- cwd=$label ---"
  printf '%s\n' "$out"

  last="$(printf '%s\n' "$out" | tail -n 1)"
  checked="$(printf '%s\n' "$out" | sed -n 's/^checked=\([0-9][0-9]*\) .*/\1/p' | tail -n 1)"
  f=""
  [ "$rc" -eq 0 ] || f="$f docker-rc=$rc"
  [ "$last" = "SMOKE-PASS" ] || f="$f last-line-not-SMOKE-PASS"
  if [ -z "$checked" ]; then
    f="$f no-checked-line"
  elif [ "$checked" -lt "$min_tools" ]; then
    f="$f checked=$checked<MIN_TOOLS=$min_tools"
  fi
  [ -z "$f" ] || fail="$fail [cwd=$label]$f"
  summary="$summary cwd=$label:checked=${checked:-none}"
done

# .NET images: an extra leg WITHOUT the entrypoint (as `docker exec` and CI
# `container:` steps run), building and running a console app with EVERY pinned
# SDK, offline. Each build is pinned to its exact SDK by a global.json (roll-forward
# disabled) in the build's own cwd, and the leg asserts `dotnet --version` there is
# that SDK: otherwise the newest SDK builds every target framework and an older SDK
# that is listed but cannot build passes. The entrypoint's `mise env`
# would hide a missing image-level DOTNET_ROOT (a built app's native launcher needs
# it), and only managed code exercises ICU.
dotnet_versions="$(python3 -c 'import sys, tomllib
v = []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        d = tomllib.load(fh).get("tools", {}).get("dotnet")
    if d is not None: v += d if isinstance(d, list) else [d]
print(" ".join(sorted(set(map(str, v)), key=lambda s: tuple(int(x) for x in s.split(".")))))' "$@")"
if [ -n "$dotnet_versions" ]; then
  n_want=$(wc -w <<< "$dotnet_versions")
  rc=0
  out="$(docker run --rm -i --network none -w /tmp --entrypoint bash \
    -e SDKS="$dotnet_versions" "$img_id" -s <<'APP' 2>&1
set -uo pipefail
ok=0
for v in $SDKS; do
  got=""; d="$(mktemp -d)"; fw="net${v%%.*}.0"
  # Everything runs with the cwd INSIDE $d: the muxer picks the SDK from a
  # global.json found by walking up from the CURRENT directory, not from the project
  # path, so a `dotnet build $d/app` from /tmp would silently use the newest SDK.
  if (cd "$d" && dotnet new globaljson --sdk-version "$v" --roll-forward disable \
        && ran="$(dotnet --version)" && { [ "$ran" = "$v" ] || { echo "global.json selected SDK $ran, not $v"; exit 1; }; } \
        && dotnet new console -o app -n app --framework "$fw" \
        && cd app && dotnet build -o "$d/out") >"$d/err" 2>&1 \
     && got="$("$d/out/app" 2>&1)" && [ "$got" = "Hello, World!" ]; then
    echo "ok   dotnet sdk $v -> $fw app (native launcher, no entrypoint, DOTNET_ROOT=${DOTNET_ROOT:-unset})"
  else
    echo "FAIL dotnet sdk $v -> $fw app: ${got:+got '$got' }$(tail -c 300 "$d/err")"; ok=1
  fi
done
exit "$ok"
APP
)" || rc=$?
  echo "smoke: --- dotnet app leg (no entrypoint) ---"
  printf '%s\n' "$out"
  # Count the positive verdicts: a leg that printed nothing (e.g. no -i, so bash -s
  # read no script and exited 0) must not pass.
  n_ok="$(grep -c '^ok   dotnet sdk ' <<< "$out" || true)"
  if [ "$rc" -ne 0 ] || [ "$n_ok" -ne "$n_want" ]; then
    fail="$fail [dotnet-app] rc=$rc ok=$n_ok/$n_want"
  fi
  summary="$summary dotnet-app:$n_ok/$n_want"
fi

if [ -n "$fail" ]; then
  echo "SMOKE RESULT: FAIL ($img):$fail"
  exit 1
fi
echo "SMOKE RESULT: PASS ($img):$summary >= MIN_TOOLS=$min_tools"
