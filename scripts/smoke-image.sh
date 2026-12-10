#!/usr/bin/env bash
# Run every mise-pinned tool inside a built image and check it reports its pinned
# version. Usage: scripts/smoke-image.sh IMAGE MISE_TOML [MISE_TOML...]
#
# The tool floor (MIN_TOOLS) is the size of the UNION of [tools] keys across the
# given manifests, so a config layer that silently drops out of
# `mise ls --current` fails the check instead of shrinking it.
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
        keys.update(tomllib.load(fh).get("tools", {}).keys())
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
    -e MISE_NOT_FOUND_AUTO_INSTALL=false -e MIN_TOOLS="$min_tools" \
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
if [ -n "$fail" ]; then
  echo "SMOKE RESULT: FAIL ($img):$fail"
  exit 1
fi
echo "SMOKE RESULT: PASS ($img):$summary >= MIN_TOOLS=$min_tools"
