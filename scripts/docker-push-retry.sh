#!/usr/bin/env bash
# Push one tag, retrying a dropped upload, and print the digest the registry took:
#   scripts/docker-push-retry.sh <repo>:<tag>
#
# Main's publish failed on 2026-12-17 on a single GHCR hiccup (`Head .../blobs/...:
# EOF` on the dotnet push, run 49957512283, 2 min into the push). A push is
# idempotent (the same tag, the same local content), so a retry is safe.
#
# The loop is scripts/retry.sh. Permanent (stops at once, exit 3): denied,
# unauthorized, "requested access to the resource is denied", name invalid, name
# unknown, 403 Forbidden; anything else (EOF, reset, 5xx, 429, a timed-out attempt)
# is retried.
#
# Proof of the push, not of the local store: docker push prints
# "<tag>: digest: sha256:<64 hex> size: <n>" once the registry accepted the manifest.
# Exactly one such line for THIS tag is required, and the digest must be one of the
# local image's RepoDigests for this repo (with the containerd image store,
# RepoDigests is set before any push, so it alone never proves a push landed: the
# push's own line does). The digest is the only thing printed on stdout.
#
# Tunables (environment, shell or command line; not .env):
#   DOCKER_PUSH_ATTEMPTS         attempts in all, 1-999                      (default 3)
#   DOCKER_PUSH_WAITS            seconds between attempts, last repeats  (default "10 30")
#   DOCKER_PUSH_ATTEMPT_TIMEOUT  seconds per attempt, 0 = none                (default 300)
#     300: the longest single green push in the last three publish jobs took 17.6 s
#     (base 26.04, job 153984741164, the full upload) and the failed one ran 120 s
#     before its EOF (dotnet, same job); 300 s is ~17x the green maximum, so a slow
#     but healthy upload is not cut, while a stalled one costs at most 5 min.
#     Worst case, every attempt timing out (30 s kill grace each):
#     3 x (300 + 30) + 10 + 30 = 1030 s.
# Exit: 0 pushed (digest on stdout); 1 failed (retries exhausted, or no/mismatched
# digest line); 2 usage or a bad tunable; 3 permanent registry error.
set -euo pipefail

me="docker-push-retry"
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 <repo>:<tag>" >&2; exit 2; }
ref="$1"
repo="${ref%:*}" tag="${ref##*:}"
# A tag is required (it is what the digest line names), and a digest ref cannot be pushed.
if [[ $ref == *@* ]] || [ "$repo" = "$ref" ] || [[ $tag == */* ]] || [ -z "$tag" ] || [ -z "$repo" ]; then
  echo "usage: $0 <repo>:<tag> (got '$ref': a tag is required, no @digest)" >&2
  exit 2
fi

# The knobs are checked here, under their own names (retry.sh would name its own).
attempts="${DOCKER_PUSH_ATTEMPTS:-3}"
waits="${DOCKER_PUSH_WAITS-10 30}"
tmo="${DOCKER_PUSH_ATTEMPT_TIMEOUT:-300}"
[[ $attempts =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: DOCKER_PUSH_ATTEMPTS must be 1-999, got '$attempts'" >&2; exit 2; }
read -r -a wait_list <<<"$waits" || true
for w in "${wait_list[@]}"; do
  [[ $w =~ ^[0-9]{1,4}$ ]] || { echo "$me: DOCKER_PUSH_WAITS must be whole seconds (0-9999), got '$waits'" >&2; exit 2; }
done
[[ $tmo =~ ^(0|[1-9][0-9]{0,4})$ ]] || { echo "$me: DOCKER_PUSH_ATTEMPT_TIMEOUT must be whole seconds (0-99999, 0 = none), got '$tmo'" >&2; exit 2; }

here="$(cd "$(dirname "$0")" && pwd)"
out="$(mktemp)"
trap 'rm -f "$out"' EXIT

rc=0
RETRY_ATTEMPTS="$attempts" RETRY_WAITS="$waits" RETRY_ATTEMPT_TIMEOUT="$tmo" \
  "$here/retry.sh" --name "$me: docker push $ref" --stdout "$out" \
  --permanent 'denied|unauthorized|requested access to the resource is denied|name invalid|name unknown|403 Forbidden' \
  -- docker push -- "$ref" || rc=$?
# The last attempt's push output (progress, the digest line), for the log.
cat "$out" >&2
[ "$rc" -eq 0 ] || exit "$rc"

lines="$(awk -v p="$tag: digest: " 'index($0, p) == 1' "$out")"
n="$(printf '%s' "$lines" | awk 'END { print NR }')"
if [ "$n" -ne 1 ] || ! [[ $lines =~ ^"$tag: digest: "(sha256:[0-9a-f]{64})" size: "[0-9]+$ ]]; then
  echo "ERROR: $me: docker push $ref exited 0 but printed $n '$tag: digest: sha256:<64 hex> size: N' line(s), want exactly 1:" >&2
  printf '%s\n' "${lines:-<none>}" >&2
  exit 1
fi
digest="${BASH_REMATCH[1]}"

local_digests="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' -- "$ref" 2>/dev/null || true)"
if ! grep -qxF -- "$repo@$digest" <<<"$local_digests"; then
  echo "ERROR: $me: the registry took $repo@$digest, which is not a RepoDigest of the local $ref:" >&2
  printf '%s\n' "${local_digests:-<none>}" >&2
  exit 1
fi
echo "$me: $ref pushed, digest $digest" >&2
printf '%s\n' "$digest"
