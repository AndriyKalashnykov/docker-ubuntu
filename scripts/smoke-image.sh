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

# -i is load-bearing: without it `bash -s` reads no script and exits 0.
# Goes through the image's real ENTRYPOINT (entry.sh), as a user's shell does.
rc=0
out="$(docker run --rm -i --network none \
  -e MISE_NOT_FOUND_AUTO_INSTALL=false -e MIN_TOOLS="$min_tools" \
  "$img_id" bash -s < "$(dirname "$0")/smoke-in-image.sh" 2>&1)" || rc=$?
printf '%s\n' "$out"

last="$(printf '%s\n' "$out" | tail -n 1)"
checked="$(printf '%s\n' "$out" | sed -n 's/^checked=\([0-9][0-9]*\) .*/\1/p' | tail -n 1)"
fail=""
[ "$rc" -eq 0 ] || fail="$fail docker-rc=$rc"
[ "$last" = "SMOKE-PASS" ] || fail="$fail last-line-not-SMOKE-PASS"
if [ -z "$checked" ]; then
  fail="$fail no-checked-line"
elif [ "$checked" -lt "$min_tools" ]; then
  fail="$fail checked=$checked<MIN_TOOLS=$min_tools"
fi
if [ -n "$fail" ]; then
  echo "SMOKE RESULT: FAIL ($img):$fail"
  exit 1
fi
echo "SMOKE RESULT: PASS ($img): checked=$checked >= MIN_TOOLS=$min_tools"
