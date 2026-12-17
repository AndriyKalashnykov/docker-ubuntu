#!/usr/bin/env bash
# Publish one built image under its tags, idempotently, and print the published digest:
#   scripts/publish-image.sh <repo> <local-tag> <key-tag>
#   Nothing may follow <key-tag> (exit 2, nothing run): floating tags move only
#   with --tags-only, after signing, so this call can never point one at an
#   unsigned digest.
#   e.g. scripts/publish-image.sh ghcr.io/o/docker-ubuntu-base 26.04 sha-3788273
# then, AFTER the digest it printed is signed, the floating tags:
#   scripts/publish-image.sh --tags-only <repo> <key-tag> <tag>...
#   e.g. scripts/publish-image.sh --tags-only ghcr.io/o/docker-ubuntu-base sha-3788273 26.04 latest
#   <key-tag> must already be published (else exit 1, nothing tagged), sit at
#   PUBLISH_EXPECT_DIGEST (the digest the caller signed; else exit 1 BEFORE any
#   tag is written) and carry this commit's revision label; the floating tags
#   then move to <repo>@PUBLISH_EXPECT_DIGEST (below) and that digest is printed.
#   build-images.yml pushes, signs, and only then runs this with the signed
#   digest, so IN CI a floating tag never names an unsigned digest, even when a
#   later step fails. Outside CI it can: a local `make push-base|java|dotnet`
#   (ALLOW_LOCAL_PUSH=1) pushes an unsigned `26.04` directly, without this script.
#   (One script, two calls, rather than signing inside this script: cosign stays
#   in its own retried workflow step, and a failed sign stops the job before any
#   floating tag moves.)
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
#                     refs/heads/main, refs/tags/v1.2.3). Required by
#                     --tags-only (the floating tags, below).
#   PUBLISH_EXPECT_DIGEST  --tags-only only, and required there (exit 2 when
#                     unset or not sha256:<64 hex>): the digest the caller signed.
#                     An environment input like the others, not an argument: the
#                     floating tags are a variadic tail, and a required input
#                     cannot be forgotten by a caller that already sets PUBLISH_*.
#   PUBLISH_REPO      owner/name of the GitHub repository (default
#                     $GITHUB_REPOSITORY), for the ancestry question below.
#                     Required when floating tags may move. `gh` reads its token
#                     from GH_TOKEN (contents: read is enough).
# The local image must also carry org.opencontainers.image.title=<the last path
# segment of <repo>> (e.g. docker-ubuntu-java): a variant built without its own
# --label flags inherits base's labels, whose revision is the same commit, so the
# revision check alone cannot tell "labelled" from "inherited". The title is
# per image, so an inherited one (docker-ubuntu-base on java) fails the check.
#
# <key-tag> is this commit's tag, sha-<7 hex> in every mode (anything else: exit 2,
# nothing run). It is the ONLY tag uploaded, once per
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
# Then, in --tags-only only, the floating tags (each <tag> after <key-tag>, in
# order: 26.04, then latest)
# move only FORWARD in history, and only from refs/heads/main (a `v*` tag run
# publishes its sha-<7> and leaves them alone). Per floating tag: the commit it
# points at now is the revision label of its current digest; the tag moves when
# that commit is an ancestor of, or equal to, PUBLISH_REVISION, asked of GitHub's
# compare API (`gh api repos/<PUBLISH_REPO>/compare/<current>...<this> --jq
# .status` under scripts/retry.sh: `ahead` or `identical` -> move). Absent tag ->
# move. No label (an image published before the label existed) -> move. `behind`
# (a re-run of an older commit), `diverged`, or a commit GitHub does not know (HTTP
# 404/422: force-pushed away, another repository) -> keep, with a ::warning. That
# 404/422 is read as "unknown" only after `gh api repos/<PUBLISH_REPO>/commits/
# <PUBLISH_REVISION>` has answered this run's own commit: any failure of that read
# (a bad token, a wrong PUBLISH_REPO, retries exhausted) fails the run instead. Not
# "is this run's commit the head of the ref": that moved tags BACKWARDS for an old
# commit's re-run of a ref whose head it still was, and left `latest` stale after a
# green run when a docs-only commit (which publishes nothing) landed during the
# publish. The compare API, not `git merge-base --is-ancestor`: the checkout is
# depth 1 with no persisted credentials, so a local ancestry test would first need
# an unbounded `git fetch --unshallow` of both commits; the API answers in one
# read with the job's own token, and names an unknown commit (404) instead of
# erroring like a missing local object. A floating tag is pointed at D
# unless it already is: `docker buildx imagetools create --tag <repo>:<tag>
# <repo>@D`, a registry-side copy of the index (no upload; with one source buildx
# keeps the bytes, so the digest is D: measured on registry:2), then read back until
# it equals D (REGISTRY_READBACK_ATTEMPTS reads, REGISTRY_READBACK_WAIT apart: a
# registry may answer a read with the old digest just after the write).
# D is printed, for signing and the SBOM check.
#
# WHICH ARMS RUN WHEN. A first publish of a commit runs: key absent -> label check ->
# push; then (--tags-only, after signing) key present -> remote label check -> per
# floating tag: read its current digest and label -> commit known -> compare ->
# point it (create -> read back). These arms run on every publish from main. Only a
# RE-RUN (or a publish of a `v*` tag of a commit main already published) runs: key
# present -> remote label check -> reuse; a floating tag that already points at D;
# --reuse-local's pull. Only an older commit's re-run, a diverged history or a
# commit GitHub does not know runs the keep arm. Those arms are proven by the
# fixtures in scripts/docker-push-retry-test.sh only (a stub docker and gh), not by
# any CI run.
#
# Every registry call goes through scripts/retry.sh (reads, tagging, compare) or
# scripts/docker-push-retry.sh (the push). A missing tag is told apart from an error
# by the registry's own answer: buildx prints `ERROR: <ref>: not found` (measured,
# registry:2, a missing tag and a missing repository alike), so only a line ending in
# `: not found`, or `manifest unknown`, is "absent" (retry.sh --expect, exit 4); a
# proxy's "404 page not found" is not, and is retried. An auth refusal in the same
# output is permanent (exit 3) and fails. Never an exit code alone.
#
# Tunables (environment; each checked here under its own name, exit 2):
#   REGISTRY_READ_ATTEMPTS         attempts per registry read/tag/compare (default 3)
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
#   per floating tag T = R (current) + R (its label) + R (this commit known to
#                        GitHub) + R (compare) + R (create) + 3 R (read-back)
#                        + 2 x 5 = 8 R + 10 = 1170 s
#   push call (never a floating tag): R (key) + P = 1175 s; a re-run R + R (label) = 290 s
#   --tags-only call, 2 tags:      R (key) + R (label) + 2 T = 2630 s
# (the commit and compare reads are GitHub API reads, under the same
# REGISTRY_READ_* knobs)
# The workflow sets tighter read values; its step comments carry that arithmetic.
# Messages on stderr; only the digest on stdout.
# Exit: 0 published (or already published; --reuse-local: reused or nothing to
# reuse); 1 failure (any registry answer other than "not found", retries exhausted,
# a timeout: never read as "absent"; a revision label mismatch; an image config
# with no config object; --tags-only with the key tag absent or at a digest other
# than PUBLISH_EXPECT_DIGEST); 2 usage (a tag after <key-tag> outside --tags-only
# included) or a bad tunable.
set -euo pipefail

me="publish-image"
mode=publish
if [ "${1:-}" = --reuse-local ]; then
  mode=reuse; shift
  [ "$#" -ge 3 ] || { echo "usage: $0 --reuse-local <repo> <local-tag> <key-tag>" >&2; exit 2; }
elif [ "${1:-}" = --tags-only ]; then
  mode=tags; shift
  [ "$#" -ge 3 ] || { echo "usage: $0 --tags-only <repo> <key-tag> <tag>..." >&2; exit 2; }
  # no local image is read in this mode: the key tag stands in for <local-tag>
  set -- "$1" "$2" "$2" "${@:3}"
  expect="${PUBLISH_EXPECT_DIGEST:-}"
  [[ $expect =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "$me: --tags-only needs PUBLISH_EXPECT_DIGEST=sha256:<64 hex> (the digest the caller signed), got '$expect'" >&2; exit 2; }
fi
[ "$#" -ge 3 ] || { echo "usage: $0 [--reuse-local] <repo> <local-tag> <key-tag> | --tags-only <repo> <key-tag> <tag>..." >&2; exit 2; }
# The push and --reuse-local calls take nothing after <key-tag>: a floating tag
# moved here would name a digest nobody has signed yet.
if [ "$mode" != tags ] && [ "$#" -gt 3 ]; then
  echo "$me: floating tags move only with --tags-only, after signing: got $(($# - 3)) tag(s) after <key-tag>; nothing run" >&2
  echo "usage: $0 [--reuse-local] <repo> <local-tag> <key-tag> | --tags-only <repo> <key-tag> <tag>..." >&2
  exit 2
fi
repo="$1" src_tag="$2" key="$3"
shift 3
tags=("$key" "$@")
tagre='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
for t in "$src_tag" "${tags[@]}"; do
  [[ $t =~ $tagre ]] || { echo "$me: '$t' is not a valid tag" >&2; exit 2; }
done
# <key-tag> is this commit's sha-<7> in every mode: a floating tag in its place
# (`publish-image.sh r 26.04 latest`) would push or reuse it as the key.
[[ $key =~ ^sha-[0-9a-f]{7}$ ]] || { echo "$me: <key-tag> must be sha-<7 lowercase hex>, got '$key'" >&2; exit 2; }
[[ $repo =~ ^[a-z0-9]([a-z0-9._/:-]*[a-z0-9])?$ ]] && [[ $repo != *@* ]] \
  || { echo "$me: '$repo' is not a valid repository" >&2; exit 2; }
rev="${PUBLISH_REVISION:-${GITHUB_SHA:-}}"
[[ $rev =~ ^[0-9a-f]{40}$ ]] || { echo "$me: PUBLISH_REVISION (or GITHUB_SHA) must be a full 40-hex commit, got '$rev'" >&2; exit 2; }
pref="${PUBLISH_REF:-${GITHUB_REF:-}}"
if [ "${#tags[@]}" -gt 1 ] && ! [[ $pref =~ ^refs/(heads|tags)/[A-Za-z0-9._/-]+$ ]]; then
  echo "$me: PUBLISH_REF (or GITHUB_REF) must be refs/heads/<b> or refs/tags/<t> to move floating tags, got '$pref'" >&2; exit 2
fi
FLOAT_REF=refs/heads/main
ghrepo="${PUBLISH_REPO:-${GITHUB_REPOSITORY:-}}"
if [ "${#tags[@]}" -gt 1 ] && [ "$pref" = "$FLOAT_REF" ] && ! [[ $ghrepo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "$me: PUBLISH_REPO (or GITHUB_REPOSITORY) must be <owner>/<name> to move floating tags, got '$ghrepo'" >&2; exit 2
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
TITLE=org.opencontainers.image.title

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
  # An answer with no config object (garbled, truncated, or a multi-platform
  # map) is an error, never "no label": that would move a floating tag.
  jq -er --arg l "$LABEL" 'if (.config|type)=="object" then (.config.Labels[$l] // "") else error("no image config") end' "$tmp/image.json" \
    || { echo "ERROR: $me: the registry's image config of $repo@$1 has no config object (not read as 'no label')" >&2; return 1; }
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

# may_move TAG CUR: may <repo>:TAG, now at digest CUR ('' = absent), move to this
# commit's digest? Prints yes or no (the reason on stderr; no = a ::warning).
# Returns 1 when the registry or GitHub cannot be read (never read as yes or no).
may_move() {
  local t="$1" cur="$2" crev rc=0 st
  if [ -z "$cur" ]; then echo "$me: $repo:$t does not exist yet: creating it" >&2; echo yes; return 0; fi
  crev="$(remote_revision "$cur")" || return 1
  if [ -z "$crev" ]; then
    echo "$me: $repo:$t ($cur) has no $LABEL label (published before the label existed): moving it" >&2; echo yes; return 0
  fi
  if [ "$crev" = "$rev" ]; then echo "$me: $repo:$t is already this commit's build ($cur)" >&2; echo yes; return 0; fi
  if ! [[ $crev =~ ^[0-9a-f]{40}$ ]]; then
    warn "$repo:$t ($cur) carries $LABEL='$crev', not a commit: NOT moving $t"; echo no; return 0
  fi
  # This run's own commit must be known to GitHub: then, and only then, a compare
  # 404/422 can mean "the tag's commit is unknown" (keep). Any failure here is an
  # error (a token or API problem must not read as "unknown").
  rr --name "$me: gh api commits/$rev" --stdout "$tmp/commit" \
    --permanent 'HTTP 401|HTTP 404|HTTP 422|bad credentials|gh auth login|GH_TOKEN' \
    -- gh api "repos/$ghrepo/commits/$rev" --jq .sha || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "ERROR: $me: cannot confirm that GitHub knows this run's commit $rev in $ghrepo (scripts/retry.sh exit $rc, see above)" >&2; return 1
  fi
  if [ "$(tr -d '[:space:]' <"$tmp/commit")" != "$rev" ]; then
    echo "ERROR: $me: GitHub answered '$(tr -d '[:space:]' <"$tmp/commit")' for commit $rev in $ghrepo" >&2; return 1
  fi
  rr --name "$me: gh api compare $crev...$rev" --stdout "$tmp/compare" \
    --permanent 'HTTP 401|bad credentials|gh auth login|GH_TOKEN' --expect 'HTTP 404|HTTP 422' \
    -- gh api "repos/$ghrepo/compare/$crev...$rev" --jq .status || rc=$?
  case "$rc" in
    0) st="$(tr -d '[:space:]' <"$tmp/compare")" ;;
    4) st=unknown ;;
    2) echo "ERROR: $me: scripts/retry.sh refused its arguments or knobs (see above)" >&2; return 1 ;;
    *) echo "ERROR: $me: cannot ask GitHub whether $crev is an ancestor of $rev (see above)" >&2; return 1 ;;
  esac
  case "$st" in
    ahead|identical)
      echo "$me: $repo:$t is at $crev, an ancestor of $rev ($st): moving it forward" >&2; echo yes ;;
    behind|diverged|unknown)
      warn "$repo:$t is at $crev; $rev is '$st' relative to it (not a descendant): NOT moving $t (a re-run of an older commit, a diverged history, or a commit GitHub does not know)"
      echo no ;;
    *) echo "ERROR: $me: GitHub's compare of $crev...$rev answered '$st', not ahead/identical/behind/diverged" >&2; return 1 ;;
  esac
}

# point_tag TAG DIGEST CUR: make <repo>:TAG (now at CUR) point at DIGEST
# (registry-side; no upload), then read it back.
point_tag() {
  local t="$1" d="$2" cur="$3" now="" n
  echo "$me: $repo:$t points at '${cur:-<absent>}': pointing it at $d" >&2
  rr --name "$me: tag $repo:$t" \
    --permanent ': not found$|manifest unknown|unauthorized|denied|forbidden' \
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
  "$here/docker-pull-retry.sh" --retry-rate-limit "$repo@$digest" || exit 1
  docker tag "$repo@$digest" "$repo:$src_tag"
  printf '%s\n' "$digest"
  exit 0
fi
if [ "$mode" = tags ]; then
  if [ -z "$digest" ]; then
    echo "ERROR: $me: $repo:$key is not in the registry: --tags-only moves floating tags to a pushed (and signed) $key only; nothing tagged" >&2
    exit 1
  fi
  # Checked BEFORE any tag is written: the digest the caller signed, not merely
  # whatever $key names now.
  if [ "$digest" != "$expect" ]; then
    echo "ERROR: $me: $repo:$key is at $digest, not the signed PUBLISH_EXPECT_DIGEST $expect: nothing tagged" >&2
    exit 1
  fi
  check_reuse "$digest"
  digest="$expect"
  echo "$me: $repo:$key is at $digest: moving ${*:-<no floating tags>} to $repo@$digest" >&2
elif [ -n "$digest" ]; then
  check_reuse "$digest"
  echo "$me: $repo:$key is already published at $digest (a re-run of this commit): NOT pushing this run's build; reusing that digest" >&2
else
  local_labels="$(docker image inspect --format "{{ index .Config.Labels \"$LABEL\" }} {{ index .Config.Labels \"$TITLE\" }}" -- "$repo:$src_tag" 2>/dev/null || true)"
  local_rev="${local_labels%% *}" local_title="${local_labels#* }"
  if [ "$local_rev" != "$rev" ]; then
    echo "ERROR: $me: the local $repo:$src_tag has $LABEL='$local_rev', want $rev (build it with --label $LABEL=$rev); nothing pushed" >&2
    exit 1
  fi
  if [ "$local_title" != "${repo##*/}" ]; then
    echo "ERROR: $me: the local $repo:$src_tag has $TITLE='$local_title', want ${repo##*/} (build it with its OWN --label $TITLE=${repo##*/} and --label $LABEL=$rev: a variant without them inherits base's labels); nothing pushed" >&2
    exit 1
  fi
  echo "$me: $repo:$key is not in the registry: pushing it" >&2
  if [ "$key" != "$src_tag" ]; then docker tag "$repo:$src_tag" "$repo:$key"; fi
  rc=0
  digest="$("$here/docker-push-retry.sh" "$repo:$key")" || rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 2 ] && exit 2; exit 1; }
fi
if [ "${#tags[@]}" -gt 1 ]; then
  if [ "$pref" != "$FLOAT_REF" ]; then
    echo "$me: $repo:$key -> $digest published; ${tags[*]:1} move only from $FLOAT_REF, not from $pref: left where they are" >&2
  else
    moved=()
    for t in "${tags[@]:1}"; do
      cur="$(remote_digest "$t")" || exit
      if [ "$cur" = "$digest" ]; then echo "$me: $repo:$t already points at $digest" >&2; moved+=("$t"); continue; fi
      ok="$(may_move "$t" "$cur")" || exit 1
      if [ "$ok" = yes ]; then point_tag "$t" "$digest" "$cur" || exit; moved+=("$t"); fi
    done
    echo "$me: $repo:{$key${moved[*]:+ ${moved[*]}}} -> $digest" >&2
  fi
fi
printf '%s\n' "$digest"
