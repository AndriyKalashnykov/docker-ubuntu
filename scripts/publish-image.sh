#!/usr/bin/env bash
# Publish one built image under its tags, idempotently, and print the published digest:
#   scripts/publish-image.sh <repo> <local-tag> <key-tag> [<tag>...]
#   e.g. scripts/publish-image.sh ghcr.io/o/docker-ubuntu-base 26.04 sha-3788273 26.04 latest
# and, BEFORE the build, the re-run half for an image others build FROM (base):
#   scripts/publish-image.sh --reuse-local <repo> <local-tag> <key-tag>
#   When <key-tag> is published (digest D), pull <repo>@D (scripts/docker-pull-retry.sh)
#   and tag it <repo>:<local-tag>, the exact ref the variants' FROM uses, then print D;
#   when the registry answers "not found", print nothing (a first run: build it). So a
#   re-run builds java/dotnet/go FROM the base users already have, not a rebuild.
#
# Inputs (environment):
#   PUBLISH_REVISION  the full 40-hex commit the image was built from (default
#                     $GITHUB_SHA). Required. Every image is built with the label
#                     org.opencontainers.image.revision=<it> (build-images.yml).
#   PUBLISH_REF       the ref this run publishes for (default $GITHUB_REF, e.g.
#                     refs/heads/main, refs/tags/v1.2.3). Required when <tag>s
#                     beyond <key-tag> are given (the floating tags, below).
#
# <key-tag> is this commit's tag (sha-<7>). It is the ONLY tag uploaded, once per
# commit (a re-run never uploads it again), and it decides what a run does:
#
#   key-tag ABSENT in the registry  -> the local <repo>:<local-tag> must carry the
#     revision label PUBLISH_REVISION; it is tagged <key-tag> and pushed through
#     scripts/docker-push-retry.sh (the one upload); the digest D is the registry's
#     own answer to that push.
#   key-tag PRESENT (digest D)      -> a RE-RUN of a commit that already published
#     (or a 7-character sha collision). The image at D must carry the revision label
#     PUBLISH_REVISION, else this fails (a different commit's image is never
#     reused). Nothing is pushed: this run's build is a NEW, different image (the
#     build is not reproducible: a re-run on 2026-12-17 moved base 7003...->1f89...
#     and java 151d...->b942... under the same sha tag), and pushing it would move a
#     digest users may already have pulled or verified. D was scanned by the run that
#     pushed it (every run scans before it pushes); this run's build is not published.
#   anything else (an auth error, retries exhausted) -> fail, nothing pushed.
#
# Then the floating tags (each <tag> after <key-tag>, in order: 26.04, then latest)
# move ONLY when PUBLISH_REVISION is still the head of PUBLISH_REF on the remote
# (`git ls-remote origin <ref> <ref>^{}`, under scripts/retry.sh; an annotated tag's
# peeled ^{} line wins: measured, `git ls-remote` prints it only when asked). So a
# re-run of an older commit, or a run that a newer push overtook, keeps sha-<7> and
# leaves 26.04/latest where they are, with a warning. A floating tag is pointed at D
# unless it already is: `docker buildx imagetools create --tag <repo>:<tag>
# <repo>@D`, a registry-side copy of the index (no upload; with one source buildx
# keeps the bytes, so the digest is D: measured on registry:2), then read back until
# it equals D (REGISTRY_READBACK_ATTEMPTS reads, REGISTRY_READBACK_WAIT apart: a
# registry may answer a read with the old digest just after the write).
# D is printed, for signing and the SBOM check.
#
# WHICH ARMS RUN WHEN. A first publish of a commit runs: key absent -> label check ->
# push -> head check -> point each floating tag (absent or stale -> create ->
# read back). These arms run on every publish. Only a RE-RUN (or a publish of a
# `v*` tag of a commit main already published) runs: key present -> remote label
# check -> reuse; a floating tag that already points at D; --reuse-local's pull.
# Only a run overtaken by a newer push runs the not-head skip. Those re-run arms are
# proven by the fixtures in scripts/docker-push-retry-test.sh only (a stub docker
# and git), not by any CI run.
#
# Every registry call goes through scripts/retry.sh (reads, tagging, ls-remote) or
# scripts/docker-push-retry.sh (the push). A missing tag is told apart from an error
# by the registry's own answer: buildx prints `ERROR: <ref>: not found` (measured,
# registry:2, a missing tag and a missing repository alike), so only a line ending in
# `: not found`, or `manifest unknown`, is "absent" (retry.sh --expect, exit 4); a
# proxy's "404 page not found" is not, and is retried. An auth refusal in the same
# output is permanent (exit 3) and fails. Never an exit code alone.
#
# Tunables (environment; each checked here under its own name, exit 2):
#   REGISTRY_READ_ATTEMPTS         attempts per registry read/tag/ls-remote (default 3)
#   REGISTRY_READ_WAITS            seconds between them             (default "10 30")
#   REGISTRY_READ_ATTEMPT_TIMEOUT  seconds per attempt, 0 = none        (default 30:
#                                  a manifest read or tag copy takes ~1-2 s)
#   REGISTRY_READ_KILL_GRACE       seconds from TERM to KILL of a timed-out read
#                                  (RETRY_KILL_GRACE; a docker CLI read exits on
#                                  TERM at once)                         (default 5)
#   REGISTRY_READBACK_ATTEMPTS     reads of a floating tag after tagging (default 3)
#   REGISTRY_READBACK_WAIT         seconds between those reads          (default 5)
#   DOCKER_PUSH_*                  the push (scripts/docker-push-retry.sh)
# Worst case per image with the defaults, every attempt timing out:
#   one read R = 3 x (30 + 5) + 10 + 30 = 145 s;  push P = 3 x (300 + 30) + 40 = 1030 s
#   per floating tag T = R (current) + R (create) + 3 R (read-back) + 2 x 5 = 735 s
#   first publish: R (key) + P + R (head) + 2 T = 145 + 1030 + 145 + 1470 = 2790 s
#   re-run:        R (key) + R (label) + R (head) + 2 T = 1905 s
# The workflow sets tighter read values; its step comments carry that arithmetic.
# Messages on stderr; only the digest on stdout.
# Exit: 0 published (or already published; --reuse-local: reused or nothing to
# reuse); 1 failure (any registry answer other than "not found", retries exhausted,
# a timeout: never read as "absent"; a revision label mismatch); 2 usage or a bad
# tunable.
set -euo pipefail

me="publish-image"
mode=publish
if [ "${1:-}" = --reuse-local ]; then
  mode=reuse; shift
  [ "$#" -eq 3 ] || { echo "usage: $0 --reuse-local <repo> <local-tag> <key-tag>" >&2; exit 2; }
fi
[ "$#" -ge 3 ] || { echo "usage: $0 [--reuse-local] <repo> <local-tag> <key-tag> [<tag>...]" >&2; exit 2; }
repo="$1" src_tag="$2" key="$3"
shift 3
tags=("$key" "$@")
tagre='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
for t in "$src_tag" "${tags[@]}"; do
  [[ $t =~ $tagre ]] || { echo "$me: '$t' is not a valid tag" >&2; exit 2; }
done
[[ $repo =~ ^[a-z0-9]([a-z0-9._/:-]*[a-z0-9])?$ ]] && [[ $repo != *@* ]] \
  || { echo "$me: '$repo' is not a valid repository" >&2; exit 2; }
rev="${PUBLISH_REVISION:-${GITHUB_SHA:-}}"
[[ $rev =~ ^[0-9a-f]{40}$ ]] || { echo "$me: PUBLISH_REVISION (or GITHUB_SHA) must be a full 40-hex commit, got '$rev'" >&2; exit 2; }
pref="${PUBLISH_REF:-${GITHUB_REF:-}}"
if [ "${#tags[@]}" -gt 1 ] && ! [[ $pref =~ ^refs/(heads|tags)/[A-Za-z0-9._/-]+$ ]]; then
  echo "$me: PUBLISH_REF (or GITHUB_REF) must be refs/heads/<b> or refs/tags/<t> to move floating tags, got '$pref'" >&2; exit 2
fi

read_attempts="${REGISTRY_READ_ATTEMPTS:-3}"
read_waits="${REGISTRY_READ_WAITS-10 30}"
read_tmo="${REGISTRY_READ_ATTEMPT_TIMEOUT:-30}"
rb_attempts="${REGISTRY_READBACK_ATTEMPTS:-3}"
rb_wait="${REGISTRY_READBACK_WAIT:-5}"
read_grace="${REGISTRY_READ_KILL_GRACE:-5}"
[[ $read_attempts =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: REGISTRY_READ_ATTEMPTS must be 1-999, got '$read_attempts'" >&2; exit 2; }
read -r -a wait_list <<<"$read_waits" || true
for w in "${wait_list[@]}"; do
  [[ $w =~ ^[0-9]{1,4}$ ]] || { echo "$me: REGISTRY_READ_WAITS must be whole seconds (0-9999), got '$read_waits'" >&2; exit 2; }
done
[[ $read_tmo =~ ^(0|[1-9][0-9]{0,4})$ ]] || { echo "$me: REGISTRY_READ_ATTEMPT_TIMEOUT must be whole seconds (0-99999, 0 = none), got '$read_tmo'" >&2; exit 2; }
[[ $rb_attempts =~ ^[1-9][0-9]?$ ]] || { echo "$me: REGISTRY_READBACK_ATTEMPTS must be 1-99, got '$rb_attempts'" >&2; exit 2; }
[[ $rb_wait =~ ^[0-9]{1,4}$ ]] || { echo "$me: REGISTRY_READBACK_WAIT must be whole seconds (0-9999), got '$rb_wait'" >&2; exit 2; }
[[ $read_grace =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: REGISTRY_READ_KILL_GRACE must be 1-999 seconds, got '$read_grace'" >&2; exit 2; }

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
LABEL=org.opencontainers.image.revision

# rr ARGS...: scripts/retry.sh with the registry-read knobs.
rr() { RETRY_ATTEMPTS="$read_attempts" RETRY_WAITS="$read_waits" RETRY_ATTEMPT_TIMEOUT="$read_tmo" RETRY_KILL_GRACE="$read_grace" "$here/retry.sh" "$@"; }
# warn MSG: stderr, and a ::warning annotation under GitHub Actions.
warn() {
  echo "WARNING: $me: $1" >&2
  if [ "${GITHUB_ACTIONS:-}" = true ]; then printf '::warning title=publish::%s\n' "$1" >&2; fi
}

# remote_digest TAG: print the registry's digest of <repo>:TAG, or nothing when the
# registry says it does not exist. Returns 1 on any other failure, 2 on a usage or
# knob error of the helper.
remote_digest() {
  local t="$1" rc=0 d
  rr --name "$me: inspect $repo:$t" --stdout "$tmp/inspect.json" \
    --permanent 'unauthorized|denied|forbidden' --expect ': not found$|manifest unknown' \
    -- docker buildx imagetools inspect --format '{{json .Manifest}}' "$repo:$t" || rc=$?
  case "$rc" in
    0)
      d="$(jq -r '.digest // empty' "$tmp/inspect.json" 2>/dev/null || true)"
      [[ $d =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "ERROR: $me: $repo:$t: no digest in the registry's answer" >&2; return 1; }
      printf '%s\n' "$d" ;;
    4) return 0 ;; # the registry answered "not found" (and no auth refusal): absent
    2) echo "ERROR: $me: scripts/retry.sh refused its arguments or knobs (see above)" >&2; return 2 ;;
    *) echo "ERROR: $me: cannot read $repo:$t from the registry (see above)" >&2; return 1 ;;
  esac
}

# remote_revision DIGEST: print the revision label of <repo>@DIGEST (empty if none).
remote_revision() {
  local rc=0
  rr --name "$me: inspect config of $repo@$1" --stdout "$tmp/image.json" \
    --permanent 'unauthorized|denied|forbidden|: not found$|manifest unknown' \
    -- docker buildx imagetools inspect --format '{{json .Image}}' "$repo@$1" || rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: $me: cannot read the image config of $repo@$1 (see above)" >&2; [ "$rc" -eq 2 ] && return 2; return 1; }
  jq -r --arg l "$LABEL" '.config.Labels[$l] // empty' "$tmp/image.json" 2>/dev/null || true
}

# check_reuse DIGEST: the published image must be this commit's build.
check_reuse() {
  local got rc=0
  got="$(remote_revision "$1")" || rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
  if [ "$got" != "$rev" ]; then
    echo "ERROR: $me: $repo:$key is $1, built from revision '${got:-<no $LABEL label>}', not $rev: refusing to reuse it (a 7-character sha collision, or an image published without the label); nothing pushed" >&2
    exit 1
  fi
  echo "$me: $repo@$1 carries $LABEL=$rev: it is this commit's build" >&2
}

# is_head: is PUBLISH_REVISION the current head of PUBLISH_REF on the remote?
# Prints yes or no; returns 1 when the remote cannot be read.
is_head() {
  local rc=0 head
  rr --name "$me: git ls-remote origin $pref" --stdout "$tmp/ls-remote" \
    --permanent 'repository not found|authentication failed|could not read username' \
    -- git -C "$here/.." ls-remote origin "$pref" "$pref^{}" || rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: $me: cannot read $pref from the remote (see above)" >&2; return 1; }
  head="$(awk -v r="$pref^{}" '$2 == r { print $1; exit }' "$tmp/ls-remote")"
  if [ -z "$head" ]; then head="$(awk -v r="$pref" '$2 == r { print $1; exit }' "$tmp/ls-remote")"; fi
  echo "$me: $pref is at '${head:-<absent>}' on the remote; this run publishes $rev" >&2
  if [ "$head" = "$rev" ]; then echo yes; else echo no; fi
}

# point_tag TAG DIGEST: make <repo>:TAG point at DIGEST (registry-side; no upload).
point_tag() {
  local t="$1" d="$2" cur now="" n
  cur="$(remote_digest "$t")" || return
  if [ "$cur" = "$d" ]; then
    echo "$me: $repo:$t already points at $d" >&2
    return 0
  fi
  echo "$me: $repo:$t points at '${cur:-<absent>}': pointing it at $d" >&2
  rr --name "$me: tag $repo:$t" \
    --permanent 'not found|manifest unknown|unauthorized|denied|forbidden' \
    -- docker buildx imagetools create --tag "$repo:$t" "$repo@$d" || return 1
  for n in $(seq "$rb_attempts"); do
    now="$(remote_digest "$t")" || return
    if [ "$now" = "$d" ]; then
      echo "$me: $repo:$t read back as $d (read $n/$rb_attempts)" >&2
      return 0
    fi
    if [ "$n" -lt "$rb_attempts" ]; then
      echo "$me: $repo:$t reads '${now:-<absent>}' after tagging (read $n/$rb_attempts); reading again in ${rb_wait}s" >&2
      sleep "$rb_wait"
    fi
  done
  echo "ERROR: $me: $repo:$t is '${now:-<absent>}' after tagging and $rb_attempts reads, want $d" >&2
  return 1
}

rc=0
digest="$(remote_digest "$key")" || rc=$?
[ "$rc" -eq 0 ] || exit "$rc"
if [ "$mode" = reuse ]; then
  if [ -z "$digest" ]; then
    echo "$me: $repo:$key is not published: nothing to reuse (build it)" >&2
    exit 0
  fi
  check_reuse "$digest"
  echo "$me: $repo:$key is already published at $digest (a re-run of this commit): pulling it as $repo:$src_tag instead of rebuilding" >&2
  "$here/docker-pull-retry.sh" "$repo@$digest" || exit 1
  docker tag "$repo@$digest" "$repo:$src_tag"
  printf '%s\n' "$digest"
  exit 0
fi
if [ -n "$digest" ]; then
  check_reuse "$digest"
  echo "$me: $repo:$key is already published at $digest (a re-run of this commit): NOT pushing this run's build; reusing that digest" >&2
else
  local_rev="$(docker image inspect --format "{{ index .Config.Labels \"$LABEL\" }}" -- "$repo:$src_tag" 2>/dev/null || true)"
  if [ "$local_rev" != "$rev" ]; then
    echo "ERROR: $me: the local $repo:$src_tag has $LABEL='$local_rev', want $rev (build it with --label $LABEL=$rev); nothing pushed" >&2
    exit 1
  fi
  echo "$me: $repo:$key is not in the registry: pushing it" >&2
  if [ "$key" != "$src_tag" ]; then docker tag "$repo:$src_tag" "$repo:$key"; fi
  rc=0
  digest="$("$here/docker-push-retry.sh" "$repo:$key")" || rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 2 ] && exit 2; exit 1; }
fi
if [ "${#tags[@]}" -gt 1 ]; then
  head="$(is_head)" || exit 1
  if [ "$head" = yes ]; then
    for t in "${tags[@]:1}"; do
      point_tag "$t" "$digest" || exit
    done
    echo "$me: $repo:{${tags[*]}} -> $digest" >&2
  else
    warn "$repo:$key -> $digest published, but $rev is no longer the head of $pref: NOT moving ${tags[*]:1} (a re-run of an older commit, or a newer push overtook this run)"
  fi
fi
printf '%s\n' "$digest"
