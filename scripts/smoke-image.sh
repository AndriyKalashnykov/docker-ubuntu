#!/usr/bin/env bash
# Run every mise-pinned tool inside a built image and check it reports its pinned
# version. Usage: scripts/smoke-image.sh IMAGE MISE_TOML [MISE_TOML...]
# The tool floor (MIN_TOOLS) is the number of [tools] entries in the given
# manifests, so a config layer that silently drops out of `mise ls --current`
# fails the check instead of shrinking it.
set -euo pipefail
[ "$#" -ge 2 ] || { echo "usage: $0 IMAGE MISE_TOML [MISE_TOML...]" >&2; exit 2; }
img="$1"; shift
min_tools="$(python3 -c 'import sys, tomllib; print(sum(len(tomllib.load(open(f, "rb"))["tools"]) for f in sys.argv[1:]))' "$@")"
echo "smoke: $img (expect >= $min_tools tools)"
# -i is load-bearing: without it `bash -s` reads no script and exits 0.
# Goes through the image's real ENTRYPOINT (entry.sh), as a user's shell does.
docker run --rm -i -e MIN_TOOLS="$min_tools" "$img" bash -s < "$(dirname "$0")/smoke-in-image.sh"
