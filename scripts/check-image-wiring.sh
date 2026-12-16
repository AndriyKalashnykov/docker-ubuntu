#!/usr/bin/env bash
# Every image build context (a directory holding a .mise.toml manifest) must be
# wired into the places that are still hand-edited per image (see the
# "Per-image registry" backlog item in CLAUDE.md). Adding the dotnet image missed
# half of them on the first pass; this gate makes a missing one fail `make lint`.
#
# For each DIR/.mise.toml (tracked or new, not gitignored):
#   - Makefile has a `smoke-DIR:` target, and `ci:` lists it;
#   - .github/workflows/build-images.yml (the reusable workflow holding the build
#     steps) has a NON-comment `make smoke-image` line for the image
#     docker-ubuntu-DIR whose MANIFESTS include DIR/.mise.toml;
#   - the `images:` block of main.yml's paths filter lists `DIR/**` (other filter
#     outputs, e.g. `dotnet:`, do not count: build/static-check key on `images`).
#   - every DIR except base (a variant: `FROM ${BASE_IMAGE}`, an ARG with no
#     default on purpose): DIR/Dockerfile line 1 is exactly the BuildKit parser
#     directive skipping InvalidDefaultArgInFrom (a directive below any comment is
#     silently ignored, and the build warning returns).
# Each arm matches the specific structure, not the text anywhere in the file: an
# unrelated mention (a comment, another filter, base/.mise.toml on every smoke
# line) must not satisfy it.
# Usage: scripts/check-image-wiring.sh [REPO_ROOT]   (default: the repo of this script)
set -euo pipefail
root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
mk="$root/Makefile"
wf="$root/.github/workflows/main.yml"
bw="$root/.github/workflows/build-images.yml"
[ -f "$mk" ] && [ -f "$wf" ] || { echo "check-image-wiring: ERROR: Makefile or main.yml missing under $root" >&2; exit 2; }
# Fail closed: without the file that holds the smoke steps nothing can be checked.
[ -f "$bw" ] || { echo "check-image-wiring: ERROR: $bw missing (the smoke-image steps live there)" >&2; exit 2; }

# --others --exclude-standard: a brand-new image dir is checked before its first commit.
dirs="$(git -C "$root" ls-files --cached --others --exclude-standard '*/.mise.toml' \
  | sed -n 's#^\([^/]*\)/\.mise\.toml$#\1#p' | sort -u)"
skip_directive='# check=skip=InvalidDefaultArgInFrom'
n=0; vn=0; bad=0
while IFS= read -r d; do
  [ -n "$d" ] || continue
  n=$((n+1))
  grep -qE "^smoke-${d}:" "$mk" || { echo "FAIL $d: no smoke-${d} target in Makefile"; bad=$((bad+1)); }
  ci_line="$(grep -E '^ci:' "$mk" || true)"
  grep -qE "[[:space:]]smoke-${d}([[:space:]]|$)" <<< "$ci_line" \
    || { echo "FAIL $d: Makefile ci: does not run smoke-${d}"; bad=$((bad+1)); }
  smoke_lines="$(grep -vE '^[[:space:]]*#' "$bw" | grep -E 'make smoke-image ' \
    | grep -F "docker-ubuntu-${d}:" | grep -F "${d}/.mise.toml" || true)"
  [ -n "$smoke_lines" ] \
    || { echo "FAIL $d: build-images.yml has no smoke-image step for docker-ubuntu-${d} with ${d}/.mise.toml"; bad=$((bad+1)); }
  images_block="$(awk '/^[[:space:]]*images:[[:space:]]*$/{f=1;next} f&&/^[[:space:]]*[A-Za-z_-]+:[[:space:]]*$/{f=0} f' "$wf")"
  grep -qE "^[[:space:]]*- '${d}/\*\*'" <<< "$images_block" \
    || { echo "FAIL $d: main.yml paths filter 'images:' lacks '${d}/**'"; bad=$((bad+1)); }
  if [ "$d" != base ]; then
    vn=$((vn+1))
    l1=""
    if [ -f "$root/$d/Dockerfile" ]; then IFS= read -r l1 < "$root/$d/Dockerfile" || true; fi
    [ "$l1" = "$skip_directive" ] \
      || { echo "FAIL $d: $d/Dockerfile line 1 is not '$skip_directive'"; bad=$((bad+1)); }
  fi
done <<< "$dirs"
[ "$n" -gt 0 ] || { echo "check-image-wiring: ERROR: found no */.mise.toml image dirs" >&2; exit 2; }
grep -qE '^[[:space:]]*images:[[:space:]]*$' "$wf" || { echo "check-image-wiring: ERROR: no 'images:' paths-filter block in $wf" >&2; exit 2; }
echo "check-image-wiring: checked $n image dir(s): $(tr '\n' ' ' <<< "$dirs")"
echo "check-image-wiring: checked $vn variant Dockerfile(s) for the line-1 check=skip directive"
if [ "$bad" -ne 0 ]; then echo "check-image-wiring: FAIL ($bad missing)"; exit 1; fi
echo "check-image-wiring: PASS"
