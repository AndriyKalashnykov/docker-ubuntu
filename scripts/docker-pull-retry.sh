#!/usr/bin/env bash
# Make a pinned image local, retrying a failed pull: scripts/docker-pull-retry.sh <ref>
#
# For the lint images `make lint` / `actionlint` / `renovate-validate` run with
# --network none. A registry blip (ghcr.io, mirror.gcr.io) would otherwise fail the
# whole gate as a false red. The refs are tag@digest pins, so a retry can only fetch
# the same bytes.
#
# An image already present locally is not pulled: an inspect of a tag@digest ref
# matches only that digest, so presence is the exact content, and a lint run on a
# box that has the image stays offline (as it was before this script existed).
#
# Tunables (environment, shell or command line; not .env):
#   DOCKER_PULL_ATTEMPTS  pull attempts in all, >= 1                 (default 3)
#   DOCKER_PULL_WAITS     seconds to wait before attempt 2, 3, ...; the last value
#                         repeats when there are more attempts than values
#                                                                     (default "10 30")
# Each attempt is reported on stderr. After the last failed attempt the script
# prints docker's last error and exits 1. A failure whose error contains
# "not found" or "manifest unknown" (case-insensitive; a missing tag or digest)
# is permanent: it exits 1 at once, error printed, with no further attempt or
# wait. Usage errors exit 2.
set -euo pipefail

me="docker-pull-retry"
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 <image-ref>" >&2; exit 2; }
ref="$1"

attempts="${DOCKER_PULL_ATTEMPTS:-3}"
waits="${DOCKER_PULL_WAITS-10 30}"
[[ $attempts =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: DOCKER_PULL_ATTEMPTS must be 1-999, got '$attempts'" >&2; exit 2; }
read -r -a wait_list <<<"$waits" || true
[ "${#wait_list[@]}" -gt 0 ] || wait_list=(0)
for w in "${wait_list[@]}"; do
  [[ $w =~ ^[0-9]{1,4}$ ]] || { echo "$me: DOCKER_PULL_WAITS must be whole seconds (0-9999), got '$waits'" >&2; exit 2; }
done

if docker image inspect -- "$ref" >/dev/null 2>&1; then
  echo "$me: $ref is present locally, no pull" >&2
  exit 0
fi

out=""
for ((i = 1; i <= attempts; i++)); do
  echo "$me: pulling $ref (attempt $i/$attempts)" >&2
  if out="$(docker pull -- "$ref" 2>&1)"; then
    echo "$me: pulled $ref (attempt $i/$attempts)" >&2
    exit 0
  fi
  echo "$me: attempt $i/$attempts failed: $(printf '%s' "$out" | tail -n 1)" >&2
  # A permanent error (the tag or digest is not on the registry) cannot heal on a
  # retry: stop at once instead of waiting out every attempt.
  if grep -qiE 'not found|manifest unknown' <<<"$out"; then
    echo "ERROR: $me: docker pull $ref failed with a permanent error (no retry):" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  if [ "$i" -lt "$attempts" ]; then
    idx=$((i - 1))
    [ "$idx" -lt "${#wait_list[@]}" ] || idx=$((${#wait_list[@]} - 1))
    echo "$me: retrying in ${wait_list[$idx]}s" >&2
    sleep "${wait_list[$idx]}"
  fi
done
echo "ERROR: $me: docker pull $ref failed after $attempts attempt(s). Last error:" >&2
printf '%s\n' "$out" >&2
exit 1
