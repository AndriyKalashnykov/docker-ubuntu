#!/usr/bin/env bash
# Make a pinned image local, retrying a failed pull:
#   scripts/docker-pull-retry.sh [--retry-rate-limit] <ref>
#
# For the lint images `make lint` / `actionlint` / `renovate-validate` run with
# --network none, and for the published base a CI re-run reuses
# (scripts/publish-image.sh --reuse-local, a repo@digest ref). A registry blip
# (ghcr.io, mirror.gcr.io) would otherwise fail the whole gate as a false red. The
# refs are pinned by digest, so a retry can only fetch the same bytes.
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
#   DOCKER_PULL_ATTEMPT_TIMEOUT  seconds per attempt, 0 = none          (default 300:
#                         the slowest lint-image pull measured 12.9 s, renovate
#                         45.25.3 in CI job 153991977804; ~23x that)
# The loop is scripts/retry.sh. Each attempt is reported on stderr (and each retry
# is a ::warning annotation under GitHub Actions). After the last failed attempt it
# prints every attempt's last error and exits 1. A failure whose error contains
# "not found", "manifest unknown" (a missing tag or digest), "denied",
# "unauthorized" (no access) or "toomanyrequests" (the registry's rate limit) is
# permanent (case-insensitive): it exits 3 at once, error printed, with no further
# attempt or wait. Usage errors exit 2.
# The rate limit is permanent PER CALLER: for the lint images (mirror.gcr.io answers
# a tag it has not cached with a 429 that no wait fixes; Docker Hub's anonymous
# window is hours) a retry only burns time, so it stops. --retry-rate-limit makes
# toomanyrequests transient, for a GHCR pull a 429 can hit briefly
# (scripts/publish-image.sh --reuse-local: the published base, by digest).
set -euo pipefail

me="docker-pull-retry"
permanent='not found|manifest unknown|denied|unauthorized|toomanyrequests'
if [ "${1:-}" = --retry-rate-limit ]; then permanent='not found|manifest unknown|denied|unauthorized'; shift; fi
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 [--retry-rate-limit] <image-ref>" >&2; exit 2; }
ref="$1"

attempts="${DOCKER_PULL_ATTEMPTS:-3}"
waits="${DOCKER_PULL_WAITS-10 30}"
tmo="${DOCKER_PULL_ATTEMPT_TIMEOUT:-300}"
[[ $attempts =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: DOCKER_PULL_ATTEMPTS must be 1-999, got '$attempts'" >&2; exit 2; }
read -r -a wait_list <<<"$waits" || true
[ "${#wait_list[@]}" -gt 0 ] || wait_list=(0)
for w in "${wait_list[@]}"; do
  [[ $w =~ ^[0-9]{1,4}$ ]] || { echo "$me: DOCKER_PULL_WAITS must be whole seconds (0-9999), got '$waits'" >&2; exit 2; }
done
[[ $tmo =~ ^(0|[1-9][0-9]{0,4})$ ]] || { echo "$me: DOCKER_PULL_ATTEMPT_TIMEOUT must be whole seconds (0-99999, 0 = none), got '$tmo'" >&2; exit 2; }

if docker image inspect -- "$ref" >/dev/null 2>&1; then
  echo "$me: $ref is present locally, no pull" >&2
  exit 0
fi

here="$(cd "$(dirname "$0")" && pwd)"
rc=0
# shellcheck disable=SC2016 # $1 and $RETRY_ATTEMPT* expand in the child bash, per attempt
RETRY_ATTEMPTS="$attempts" RETRY_WAITS="$waits" RETRY_ATTEMPT_TIMEOUT="$tmo" \
  "$here/retry.sh" --name "$me: docker pull $ref" \
  --permanent "$permanent" -- \
  bash -c 'docker pull -- "$1" && echo "'"$me"': pulled $1 (attempt $RETRY_ATTEMPT/$RETRY_ATTEMPTS)" >&2' _ "$ref" \
  || rc=$?
case "$rc" in
  0 | 2 | 3) exit "$rc" ;;
  *) exit 1 ;;
esac
