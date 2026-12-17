#!/usr/bin/env bash
# shellcheck disable=SC2015 # every "A && { count; echo; } || { count; echo; }" here has a B that always succeeds
# Offline fixture tests for scripts/docker-push-retry.sh and scripts/publish-image.sh
# (part of `make lint`). A stub `docker` first on PATH models a registry as one file
# per tag under $REMOTE (its content: the digest):
#   push -- REPO:TAG       fails the first PUSH_FAILS calls (stderr PUSH_ERR), then
#                          prints "TAG: digest: D size: 856" (D: the Nth word of
#                          PUSH_DIGESTS for the Nth push, else DIG_A; PUSH_LINE=none
#                          prints no digest line, =two prints it twice, =other names
#                          another tag) and records the tag in $REMOTE
#   image inspect ... REF  prints LOCAL_DIGESTS (default REPO@DIG_A); with the
#                          label format, "LOCAL_REVISION LOCAL_TITLE" (defaults: REV
#                          and the last path segment of the repository)
#   tag A B                recorded only
#   pull -- REF            fails the first PULL_FAILS calls (PULL_ERR); image inspect
#                          of a repo@digest ref succeeds only when PRESENT=1
#   buildx imagetools inspect --format F REF   fails the first INSPECT_FAILS calls
#                          (INSPECT_ERR), then prints {"digest":D} or "ERROR: REF: not found";
#                          for the .Image format of REPO@D, a config whose revision
#                          label is D's entry in REMOTE_REVISIONS ("D=rev,D=rev"),
#                          else REMOTE_REVISION (default REV; empty = an empty label);
#                          REMOTE_CONFIG=noconfig answers JSON without a config
#                          object, =garbled answers text that is not JSON (for
#                          every digest, or only REMOTE_CONFIG_FOR when set)
#   buildx imagetools create --tag REPO:TAG REPO@D   fails the first CREATE_FAILS
#                          calls (CREATE_ERR), then writes D for TAG (CREATE_NOOP=1:
#                          not; CREATE_LAG=N: only after N read-backs of that tag)
# A stub `gh` answers `gh api repos/<repo>/compare/A...B --jq .status` with
# GH_STATUS (default ahead), fails the first GH_FAILS compare calls (GH_ERR, exit
# 1); `gh api repos/<repo>/commits/C --jq .sha` with GH_COMMIT_SHA (default C),
# failing the first GH_COMMIT_FAILS commit calls (GH_COMMIT_ERR, exit 1).
# publish-image.sh runs with PUBLISH_REVISION=REV, PUBLISH_REF=refs/heads/main and
# PUBLISH_REPO=o/r unless a case says otherwise. Stub `sleep` and `timeout` record their arguments; `timeout` runs the
# command, or with TIMEOUT_RC set returns that at once (a timed-out attempt). Every
# case asserts the exit code, stdout (exactly the digest, or empty), the docker
# calls that matter and a message.
# Usage: scripts/docker-push-retry-test.sh
set -euo pipefail

cd "$(dirname "$0")/.."
PUSH="$(pwd)/scripts/docker-push-retry.sh" PUB="$(pwd)/scripts/publish-image.sh"
for s in "$PUSH" "$PUB" scripts/retry.sh; do [ -x "$s" ] || { echo "HARNESS: $s is not executable"; exit 1; }; done
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >>"$STUB_LOG"
cnt() { grep -c "^docker $1" "$STUB_LOG" || true; }
case "$1 ${2:-}" in
  "push --")
    ref="$3" repo="${3%:*}" tag="${3##*:}" n=$(cnt push)
    if [ "$n" -le "${PUSH_FAILS:-0}" ]; then echo "${PUSH_ERR:-stub: push failure $n}" >&2; exit 1; fi
    read -r -a ds <<<"${PUSH_DIGESTS:-}"
    d="${ds[$((n - 1))]:-$DIG_A}"
    echo "The push refers to repository [$repo]"
    echo "5f70bf18a086: Pushed"
    case "${PUSH_LINE:-one}" in
      none) ;;
      two) echo "$tag: digest: $d size: 856"; echo "$tag: digest: $d size: 856" ;;
      other) echo "elsewhere: digest: $d size: 856" ;;
      *) echo "$tag: digest: $d size: 856" ;;
    esac
    printf '%s' "$d" >"$REMOTE/$tag" ;;
  "image inspect")
    ref="${*: -1}"
    # publish-image.sh's local revision-label read
    r="${ref%:*}"
    case "$*" in *image.revision*) printf '%s %s\n' "${LOCAL_REVISION-$REV}" "${LOCAL_TITLE-${r##*/}}"; exit 0 ;; esac
    # a repo@digest ref (docker-pull-retry.sh's presence check) is local only if PRESENT=1
    if [[ $ref == *@* ]]; then [ "${PRESENT:-0}" = 1 ]; exit; fi
    printf '%s\n' "${LOCAL_DIGESTS:-${ref%:*}@$DIG_A}" ;;
  "pull --")
    n=$(cnt pull)
    if [ "$n" -le "${PULL_FAILS:-0}" ]; then echo "${PULL_ERR:-stub: pull failure $n}" >&2; exit 1; fi
    echo "stub: pulled $3" ;;
  "tag "*) : ;;
  "buildx imagetools")
    ref="${*: -1}"
    case "$3" in
      inspect)
        n=$(cnt 'buildx imagetools inspect')
        if [ "$n" -le "${INSPECT_FAILS:-0}" ]; then echo "${INSPECT_ERR:-ERROR: stub: EOF}" >&2; exit 1; fi
        if [ "$5" = '{{json .Image}}' ]; then
          if [ -z "${REMOTE_CONFIG_FOR:-}" ] || [ "${ref##*@}" = "$REMOTE_CONFIG_FOR" ]; then
            case "${REMOTE_CONFIG:-}" in
              noconfig) echo '{"architecture":"amd64"}'; exit 0 ;;
              garbled) echo 'Name: x MediaType: y'; exit 0 ;;
            esac
          fi
          rv="${REMOTE_REVISION-$REV}"
          IFS=, read -r -a rvs <<<"${REMOTE_REVISIONS:-}"
          for p in "${rvs[@]}"; do [ "${p%%=*}" = "${ref##*@}" ] && rv="${p#*=}"; done
          printf '{"architecture":"amd64","config":{"Labels":{"org.opencontainers.image.revision":"%s"}}}\n' "$rv"
          exit 0
        fi
        tag="${ref##*:}"
        # CREATE_LAG=N: the first N reads after a create still answer the old digest
        if [ -f "$REMOTE/$tag.pending" ]; then
          lag=$(cat "$REMOTE/$tag.lag" 2>/dev/null || echo 0)
          if [ "$lag" -ge "${CREATE_LAG:-0}" ]; then mv "$REMOTE/$tag.pending" "$REMOTE/$tag"
          else echo $((lag + 1)) >"$REMOTE/$tag.lag"; fi
        fi
        if [ -f "$REMOTE/$tag" ]; then printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"%s","size":856}\n' "$(cat "$REMOTE/$tag")"
        else echo "ERROR: $ref: not found" >&2; exit 1; fi ;;
      create)
        # create --tag REPO:TAG REPO@D
        n=$(cnt 'buildx imagetools create')
        if [ "$n" -le "${CREATE_FAILS:-0}" ]; then echo "${CREATE_ERR:-ERROR: stub: EOF}" >&2; exit 1; fi
        tag="${5##*:}" d="${6##*@}"
        if [ "${CREATE_NOOP:-0}" != 1 ]; then printf '%s' "$d" >"$REMOTE/$tag.pending"; fi ;;
      *) echo "stub: unexpected docker $*" >&2; exit 99 ;;
    esac ;;
  *) echo "stub: unexpected docker $*" >&2; exit 99 ;;
esac
STUB
cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$STUB_LOG"
if [ "$1 $3 $4" = "api --jq .sha" ] && [[ $2 == repos/*/commits/* ]]; then
  n=$(grep -c '^gh api repos/[^ ]*/commits/' "$STUB_LOG" || true)
  if [ "$n" -le "${GH_COMMIT_FAILS:-0}" ]; then echo "${GH_COMMIT_ERR:-Get \"https://api.github.com/repos/o/r/commits\": read: connection reset by peer}" >&2; exit 1; fi
  echo "${GH_COMMIT_SHA:-${2##*/}}"; exit 0
fi
[ "$1 $3 $4" = "api --jq .status" ] && [[ $2 == repos/*/compare/*...* ]] || { echo "stub: unexpected gh $*" >&2; exit 99; }
n=$(grep -c '^gh api repos/[^ ]*/compare/' "$STUB_LOG" || true)
if [ "$n" -le "${GH_FAILS:-0}" ]; then echo "${GH_ERR:-Get \"https://api.github.com/repos/o/r/compare\": read: connection reset by peer}" >&2; exit 1; fi
echo "${GH_STATUS:-ahead}"
STUB
cat >"$TMP/bin/timeout" <<'STUB'
#!/usr/bin/env bash
printf 'timeout %s\n' "$*" >>"$STUB_LOG"
# a timed-out attempt really lasts its duration ($2), as retry.sh checks
if [ -n "${TIMEOUT_RC:-}" ]; then command -p sleep "$2"; echo "stub: timed out" >&2; exit "$TIMEOUT_RC"; fi
shift 2
exec "$@"
STUB
# shellcheck disable=SC2016 # literal stub body
printf '%s\n' '#!/usr/bin/env bash' 'printf "sleep %s\n" "$*" >>"$STUB_LOG"' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/docker" "$TMP/bin/gh" "$TMP/bin/timeout" "$TMP/bin/sleep"

DIG_A="sha256:$(printf 'a%.0s' {1..64})"
DIG_B="sha256:$(printf 'b%.0s' {1..64})"
R=ghcr.io/o/img
REV=0123456789abcdef0123456789abcdef01234567
OTHER=fedcba9876543210fedcba9876543210fedcba98

pass=0 failn=0
# run_case NAME WANT_RC WANT_STDOUT WANT_ERE CALLS_ERE WANT_CALLS [REMOTE_SEED] [VAR=V ...] -- CMD ARGS...
#   WANT_STDOUT: exact stdout ('' = empty). CALLS_ERE/WANT_CALLS: number of stub-log
#   lines matching CALLS_ERE. REMOTE_SEED: "tag=digest,tag=digest" ('-' = empty registry).
run_case() {
  local name="$1" want_rc="$2" want_so="$3" want="$4" cre="$5" wcalls="$6" seed="$7"; shift 7
  local envs=() kv
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  rm -rf "$TMP/remote"; mkdir "$TMP/remote"; : >"$TMP/log"
  if [ "$seed" != - ]; then
    IFS=, read -r -a kv <<<"$seed"
    for p in "${kv[@]}"; do printf '%s' "${p#*=}" >"$TMP/remote/${p%%=*}"; done
  fi
  local so rc=0 calls ok=1
  so="$(env -u DOCKER_PUSH_ATTEMPTS -u DOCKER_PUSH_WAITS -u DOCKER_PUSH_ATTEMPT_TIMEOUT -u RETRY_ATTEMPTS \
        -u RETRY_WAITS -u RETRY_ATTEMPT_TIMEOUT -u RETRY_KILL_GRACE -u GITHUB_ACTIONS -u GITHUB_SHA -u GITHUB_REF -u GITHUB_REPOSITORY \
        -u REGISTRY_READ_ATTEMPTS -u REGISTRY_READ_WAITS -u REGISTRY_READ_ATTEMPT_TIMEOUT -u REGISTRY_READ_KILL_GRACE \
        -u REGISTRY_READBACK_ATTEMPTS -u REGISTRY_READBACK_WAIT -u PUBLISH_EXPECT_DIGEST \
        PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" REMOTE="$TMP/remote" DIG_A="$DIG_A" REV="$REV" \
        PUBLISH_REVISION="$REV" PUBLISH_REF=refs/heads/main PUBLISH_REPO=o/r "${envs[@]}" "$@" 2>"$TMP/err")" || rc=$?
  calls=$(grep -cE -- "$cre" "$TMP/log" || true)
  [ "$rc" = "$want_rc" ] && [ "$so" = "$want_so" ] && [ "$calls" = "$wcalls" ] && grep -qE -- "$want" "$TMP/err" || ok=0
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1)); printf 'ok   %-34s rc=%s calls(%s)=%s\n' "$name" "$rc" "$cre" "$calls"
  else
    failn=$((failn + 1))
    printf 'FAIL %-34s rc=%s stdout=[%s] calls=%s (want rc=%s stdout=[%s] calls=%s /%s/)\n' \
      "$name" "$rc" "$so" "$calls" "$want_rc" "$want_so" "$wcalls" "$want"
    sed 's/^/     | /' "$TMP/err"; sed 's/^/     log| /' "$TMP/log"
  fi
}
# remote_is TAG DIGEST: assert the stub registry's state after the last case.
remote_is() {
  local got; got="$(cat "$TMP/remote/$1" 2>/dev/null || echo '<absent>')"
  if [ "$got" = "$2" ]; then pass=$((pass + 1)); echo "ok     remote $1 = ${2:0:15}..."
  else failn=$((failn + 1)); echo "FAIL   remote $1 = $got, want $2"; fi
}

# --- docker-push-retry.sh ----------------------------------------------------------
run_case push-ok                 0 "$DIG_A" 'pushed, digest'            '^docker push' 1 - -- "$PUSH" "$R:26.04"
run_case push-eof-then-ok        0 "$DIG_A" 'attempts=2'                '^docker push' 2 - PUSH_FAILS=1 \
  'PUSH_ERR=failed to do request: Head "https://ghcr.io/v2/o/img/blobs/sha256:07": EOF' -- "$PUSH" "$R:26.04"
grep -qx 'sleep 10' "$TMP/log" && { pass=$((pass + 1)); echo "ok     push-eof waited 10s"; } || { failn=$((failn + 1)); echo "FAIL   push-eof did not wait 10s"; }
run_case push-timeout-argv       0 "$DIG_A" 'pushed'                    '^timeout --kill-after=30 300 docker push -- ' 1 - -- "$PUSH" "$R:t1"
run_case push-timeout-knob       0 "$DIG_A" 'pushed'                    '^timeout --kill-after=30 42 docker push' 1 - DOCKER_PUSH_ATTEMPT_TIMEOUT=42 -- "$PUSH" "$R:t1"
run_case push-denied-stops       3 ''       'permanent error'           '^docker push' 1 - PUSH_FAILS=9 \
  'PUSH_ERR=denied: permission_denied: write_package' -- "$PUSH" "$R:26.04"
run_case push-unauthorized-stops 3 ''       'permanent error'           '^docker push' 1 - PUSH_FAILS=9 \
  'PUSH_ERR=unauthorized: authentication required' -- "$PUSH" "$R:26.04"
run_case push-exhausted          1 ''       'failed after 3 attempt'    '^docker push' 3 - PUSH_FAILS=9 -- "$PUSH" "$R:26.04"
run_case push-attempts-knob      1 ''       'failed after 1 attempt'    '^docker push' 1 - PUSH_FAILS=9 DOCKER_PUSH_ATTEMPTS=1 -- "$PUSH" "$R:26.04"
run_case push-no-digest-line     1 ''       "printed 0 '26.04: digest"  '^docker push' 1 - PUSH_LINE=none -- "$PUSH" "$R:26.04"
run_case push-two-digest-lines   1 ''       'printed 2'                 '^docker push' 1 - PUSH_LINE=two -- "$PUSH" "$R:26.04"
run_case push-other-tag-line     1 ''       'printed 0'                 '^docker push' 1 - PUSH_LINE=other -- "$PUSH" "$R:26.04"
run_case push-digest-not-local   1 ''       'not a RepoDigest of the local' '^docker push' 1 - "LOCAL_DIGESTS=$R@$DIG_B" -- "$PUSH" "$R:26.04"
run_case push-digest-other-repo  1 ''       'not a RepoDigest of the local' '^docker push' 1 - "LOCAL_DIGESTS=ghcr.io/o/other@$DIG_A" -- "$PUSH" "$R:26.04"
run_case push-no-tag             2 ''       'a tag is required'         '^docker' 0 - -- "$PUSH" "ghcr.io/o/img"
run_case push-digest-ref         2 ''       'no @digest'                '^docker' 0 - -- "$PUSH" "$R@$DIG_A"
run_case push-no-arg             2 ''       'usage:'                    '^docker' 0 - -- "$PUSH"
run_case push-port-no-tag        2 ''       'a tag is required'         '^docker' 0 - -- "$PUSH" "localhost:5001/x"

# --- publish-image.sh: the idempotent-publish decision ------------------------------
run_case pub-absent-pushes-key-once 0 "$DIG_A" 'is not in the registry: pushing it' '^docker (push|buildx imagetools create)' 1 - \
  -- "$PUB" "$R" 26.04 sha-1234567
remote_is sha-1234567 "$DIG_A"; remote_is 26.04 '<absent>'; remote_is latest '<absent>'
# then, after signing, the floating tags in --tags-only, in order
run_case tags-only-order            0 "$DIG_A" 'read back as' '^docker (push|tag)' 0 \
  "sha-1234567=$DIG_A" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
order="$(sed -n -e 's/^docker push -- //p' -e 's/^docker buildx imagetools create --tag \([^ ]*\) .*/\1/p' "$TMP/log" | paste -sd' ' -)"
[ "$order" = "$R:26.04 $R:latest" ] && { pass=$((pass + 1)); echo "ok     order: tag 26.04, then latest"; } \
  || { failn=$((failn + 1)); echo "FAIL   order: $order"; }
remote_is sha-1234567 "$DIG_A"; remote_is 26.04 "$DIG_A"; remote_is latest "$DIG_A"
run_case pub-present-reuses         0 "$DIG_B" 'already published at .* NOT pushing' '^docker (push|tag|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B" -- "$PUB" "$R" 26.04 sha-1234567
run_case tags-only-already-points   0 "$DIG_B" '26.04 already points at' '^docker (push|tag|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B,26.04=$DIG_B,latest=$DIG_B" "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
# F2: the push and --reuse-local calls refuse a tag after <key-tag> (exit 2, nothing
# run): floating tags move only with --tags-only, after the digest is signed.
run_case pub-floating-refused       2 ''       'floating tags move only with --tags-only, after signing: got 2 tag' '^(docker|gh)' 0 \
  "sha-1234567=$DIG_B" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
remote_is 26.04 '<absent>'; remote_is latest '<absent>'
run_case pub-one-floating-refused   2 ''       'floating tags move only with --tags-only, after signing: got 1 tag' '^(docker|gh)' 0 - \
  -- "$PUB" "$R" 26.04 sha-1234567 latest
run_case pub-present-repoints-stale 0 "$DIG_B" 'pointing it at' '^docker buildx imagetools create --tag' 2 \
  "sha-1234567=$DIG_B,26.04=$DIG_A" "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is 26.04 "$DIG_B"; remote_is latest "$DIG_B"
grep -q '^docker push' "$TMP/log" && { failn=$((failn + 1)); echo "FAIL   re-point case pushed"; } || { pass=$((pass + 1)); echo "ok     re-point case pushed nothing"; }
run_case pub-repoint-not-landed     1 ''       'after tagging and 3 reads, want' '^docker push' 0 \
  "sha-1234567=$DIG_B" CREATE_NOOP=1 "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-inspect-unauthorized   1 ''       'cannot read .*sha-1234567' '^docker push' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: unauthorized: authentication required' -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-inspect-notfound-and-denied 1 ''  'cannot read'              '^docker push' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: denied: not found or no access' -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-inspect-transient-then-absent 0 "$DIG_A" 'attempt 1/3 failed .*EOF' '^docker push' 1 - INSPECT_FAILS=1 \
  -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-inspect-exhausted      1 ''       'failed after 3 attempt'   '^docker push' 0 - INSPECT_FAILS=9 \
  -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-absent-tag-copy-fails 1 ''       'after tagging and 3 reads, want'      '^docker buildx imagetools create' 1 \
  "sha-1234567=$DIG_A" CREATE_NOOP=1 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-push-denied-stops      1 ''       'permanent error'          '^docker push' 1 - PUSH_FAILS=9 'PUSH_ERR=denied' \
  -- "$PUB" "$R" 26.04 sha-1234567
# --- publish-image.sh --reuse-local: a re-run builds the variants FROM the published base
run_case reuse-published-pulls-and-tags 0 "$DIG_B" 'pulling it as .*:26.04 instead of rebuilding' '^docker pull -- ghcr.io/o/img@'"$DIG_B"'$' 1 \
  "sha-1234567=$DIG_B" -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
grep -qx "docker tag $R@$DIG_B $R:26.04" "$TMP/log" && { pass=$((pass + 1)); echo "ok     reuse tagged the FROM ref $R:26.04"; } \
  || { failn=$((failn + 1)); echo "FAIL   reuse did not tag $R@$DIG_B as $R:26.04"; cat "$TMP/log"; }
grep -q '^docker push' "$TMP/log" && { failn=$((failn + 1)); echo "FAIL   reuse pushed"; } || { pass=$((pass + 1)); echo "ok     reuse pushed nothing"; }
run_case reuse-absent-builds        0 ''       'not published: nothing to reuse' '^docker (pull|tag|push)' 0 - -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-denied-stops         1 ''       'cannot read .*sha-1234567' '^docker (pull|tag)' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: denied: requested access to the resource is denied' -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-exhausted-stops      1 ''       'failed after 3 attempt'   '^docker (pull|tag)' 0 - INSPECT_FAILS=9 \
  -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-timeout-stops        1 ''       'attempt timed out'        '^docker (pull|tag)' 0 - TIMEOUT_RC=124 REGISTRY_READ_ATTEMPT_TIMEOUT=1 \
  -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-pull-fails           1 ''       'docker pull .* failed after 3' '^docker pull' 3 "sha-1234567=$DIG_B" PULL_FAILS=9 \
  -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-floating-refused     2 ''       'floating tags move only with --tags-only, after signing' '^(docker|gh)' 0 \
  "sha-1234567=$DIG_B" -- "$PUB" --reuse-local "$R" 26.04 sha-1234567 latest
run_case reuse-usage                2 ''       'usage: .*--reuse-local'   '^docker' 0 - -- "$PUB" --reuse-local "$R" 26.04
run_case pub-usage                  2 ''       'usage:'                   '^docker' 0 - -- "$PUB" "$R" 26.04
run_case pub-bad-tag                2 ''       'is not a valid tag'       '^docker' 0 - -- "$PUB" "$R" 26.04 'sha 1'
# <key-tag> must be sha-<7 hex> in every mode: a floating tag as the key is refused.
run_case pub-key-not-sha            2 ''       '<key-tag> must be sha-<7' '^(docker|gh)' 0 - -- "$PUB" "$R" 26.04 latest
run_case reuse-key-not-sha          2 ''       '<key-tag> must be sha-<7' '^(docker|gh)' 0 - -- "$PUB" --reuse-local "$R" 26.04 sha-123456
run_case tags-only-key-not-sha      2 ''       '<key-tag> must be sha-<7' '^(docker|gh)' 0 - "PUBLISH_EXPECT_DIGEST=$DIG_A" \
  -- "$PUB" --tags-only "$R" 26.04 latest
run_case tags-only-bad-tag         2 ''       "'la test' is not a valid tag" '^docker' 0 - "PUBLISH_EXPECT_DIGEST=$DIG_A" \
  -- "$PUB" --tags-only "$R" sha-1234567 'la test'

# --- "absent" is only buildx's own answer (`ERROR: <ref>: not found`) ---------------
# A proxy/CDN "404 page not found" is NOT "absent": it is retried, and on exhaustion
# the run fails without pushing (reading it as absent would push a second sha-<7>).
run_case pub-404-page-not-found-not-absent 1 '' 'failed after 3 attempt' '^docker push' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: unexpected status from HEAD request to https://ghcr.io/v2/o/img/manifests/sha-1234567: 404 page not found' \
  -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-manifest-unknown-is-absent 0 "$DIG_A" 'is not in the registry: pushing it' '^docker push' 1 - INSPECT_FAILS=1 \
  'INSPECT_ERR=ERROR: manifest unknown: manifest unknown' -- "$PUB" "$R" 26.04 sha-1234567

# --- the revision label: a reused sha-<7> must be this commit's build -------------
run_case pub-reuse-revision-mismatch 1 ''      'built from revision .fedcba98.*refusing to reuse' '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B" "REMOTE_REVISION=$OTHER" -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-reuse-no-label         1 ''       'no org.opencontainers.image.revision label' '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B" REMOTE_REVISION= -- "$PUB" "$R" 26.04 sha-1234567
run_case reuse-local-revision-mismatch 1 ''    'refusing to reuse'        '^docker (pull|tag)' 0 \
  "sha-1234567=$DIG_B" "REMOTE_REVISION=$OTHER" -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case pub-local-label-missing    1 ''       "has org.opencontainers.image.revision='', want $REV" '^docker (push|tag)' 0 - \
  LOCAL_REVISION= -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-no-revision            2 ''       'PUBLISH_REVISION .* must be a full 40-hex' '^docker' 0 - PUBLISH_REVISION= \
  -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-revision-from-github-sha 0 "$DIG_A" 'pushing it' '^docker push' 1 - PUBLISH_REVISION= "GITHUB_SHA=$REV" \
  -- "$PUB" "$R" 26.04 sha-1234567

# --- floating tags move only FORWARD (the current tag's commit is an ancestor) ----
# A re-run of an OLDER commit: latest is at OTHER's image, REV is behind it -> kept.
run_case pub-backwards-rerun-keeps   0 "$DIG_B" "NOT moving 26.04" '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B,26.04=$DIG_A,latest=$DIG_A" "REMOTE_REVISIONS=$DIG_A=$OTHER,$DIG_B=$REV" GH_STATUS=behind \
  "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is 26.04 "$DIG_A"; remote_is latest "$DIG_A"
grep -qxF "gh api repos/o/r/compare/$OTHER...$REV --jq .status" "$TMP/log" && { pass=$((pass + 1)); echo "ok     compare asks <current>...<this run>"; } \
  || { failn=$((failn + 1)); echo "FAIL   compare argv"; cat "$TMP/log"; }
run_case pub-backwards-gha-warning   0 "$DIG_B" '^::warning title=publish::.*is .behind. relative to it.*NOT moving latest' '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_B,26.04=$DIG_A,latest=$DIG_A" "REMOTE_REVISIONS=$DIG_A=$OTHER,$DIG_B=$REV" GH_STATUS=behind GITHUB_ACTIONS=true \
  "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
# A docs-only commit landed during this publish (this commit is no longer main's
# head, and the docs commit publishes nothing): the tags were at an OLDER image
# commit (OTHER), REV is ahead of it -> they still move.
run_case pub-overtaken-by-docs-moves 0 "$DIG_A" 'an ancestor of .* \(ahead\): moving it forward' '^docker buildx imagetools create' 2 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_STATUS=ahead "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is 26.04 "$DIG_A"; remote_is latest "$DIG_A"
run_case pub-diverged-keeps          0 "$DIG_A" "is 'diverged' relative to it.*NOT moving 26.04" '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_STATUS=diverged "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is latest "$DIG_B"
run_case pub-unknown-commit-keeps    0 "$DIG_A" "is 'unknown' relative to it" '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_FAILS=9 'GH_ERR=gh: Not Found (HTTP 404)' \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-missing-label-moves     0 "$DIG_A" 'has no org.opencontainers.image.revision label .*: moving it' '^(docker buildx imagetools create|gh )' 2 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is latest "$DIG_A"
run_case pub-same-commit-moves       0 "$DIG_A" "already this commit's build" '^(docker buildx imagetools create|gh )' 2 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-absent-floating-no-compare 0 "$DIG_A" 'does not exist yet: creating it' '^gh ' 0 "sha-1234567=$DIG_A" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
# --- round 4 D2: this run's own commit must be known to GitHub before a compare
# 404/422 may be read as "unknown" (keep): any failure of that read is an error.
run_case pub-commit-422-fails        1 ''       "cannot confirm that GitHub knows this run's commit $REV" '^(docker buildx imagetools create|gh api [^ ]*/compare/)' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_COMMIT_FAILS=9 'GH_COMMIT_ERR=gh: No commit found for SHA (HTTP 422)' \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
grep -c '^gh api repos/o/r/commits/' "$TMP/log" | grep -qx 1 && { pass=$((pass + 1)); echo "ok     commit 422 is permanent: one call"; } \
  || { failn=$((failn + 1)); echo "FAIL   commit 422 was retried"; cat "$TMP/log"; }
run_case pub-commit-401-fails        1 ''       "cannot confirm that GitHub knows" '^(docker buildx imagetools create|gh api [^ ]*/compare/)' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_COMMIT_FAILS=9 'GH_COMMIT_ERR=gh: Bad credentials (HTTP 401)' \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-commit-exhausted-fails  1 ''       "cannot confirm that GitHub knows" '^gh api [^ ]*/commits/' 3 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_COMMIT_FAILS=9 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-commit-other-sha-fails  1 ''       "GitHub answered '$OTHER' for commit $REV" '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" "GH_COMMIT_SHA=$OTHER" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-commit-transient-moves  0 "$DIG_A" 'gh api commits/.*attempts=2' '^docker buildx imagetools create' 2 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_COMMIT_FAILS=1 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
grep -qxF "gh api repos/o/r/commits/$REV --jq .sha" "$TMP/log" && { pass=$((pass + 1)); echo "ok     commit read asks for this run's commit"; } \
  || { failn=$((failn + 1)); echo "FAIL   commit read argv"; cat "$TMP/log"; }
# --- round 4 D4: an image config without a config object is an error, never "no label"
run_case pub-float-config-missing-fails 1 ''    "config of $R@$DIG_B has no config object" '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" REMOTE_CONFIG=noconfig "REMOTE_CONFIG_FOR=$DIG_B" \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-float-config-garbled-fails 1 ''    "config of $R@$DIG_B has no config object" '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" REMOTE_CONFIG=garbled "REMOTE_CONFIG_FOR=$DIG_B" \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is latest "$DIG_B"
run_case pub-reuse-config-garbled-fails 1 ''    'has no config object' '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B" REMOTE_CONFIG=garbled -- "$PUB" "$R" 26.04 sha-1234567
# --- round 4 D3: --tags-only moves floating tags to the published (signed) key only
run_case tags-only-moves             0 "$DIG_B" 'moving 26.04 latest to ' '^docker (push|tag)' 0 \
  "sha-1234567=$DIG_B" "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is 26.04 "$DIG_B"; remote_is latest "$DIG_B"
run_case tags-only-key-absent-fails  1 ''       'is not in the registry: --tags-only moves floating tags' '^docker (push|tag|buildx imagetools create)' 0 - \
  "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is latest '<absent>'
run_case tags-only-revision-mismatch 1 ''       'refusing to reuse' '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_B" "REMOTE_REVISION=$OTHER" "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case tags-only-keeps-backwards   0 "$DIG_B" 'NOT moving latest' '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_B,26.04=$DIG_A,latest=$DIG_A" "REMOTE_REVISIONS=$DIG_A=$OTHER,$DIG_B=$REV" GH_STATUS=behind \
  "PUBLISH_EXPECT_DIGEST=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
# round 5 P1: the key must sit at the digest the caller signed, checked before any create
run_case tags-only-key-not-signed-fails 1 ''    'is at sha256:b+, not the signed PUBLISH_EXPECT_DIGEST' '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_B" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is 26.04 '<absent>'; remote_is latest '<absent>'
run_case tags-only-expect-unset      2 ''       'needs PUBLISH_EXPECT_DIGEST' '^(docker|gh)' 0 \
  "sha-1234567=$DIG_B" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case tags-only-expect-malformed  2 ''       'needs PUBLISH_EXPECT_DIGEST' '^(docker|gh)' 0 \
  "sha-1234567=$DIG_B" PUBLISH_EXPECT_DIGEST=sha256:abc -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case tags-only-usage             2 ''       'usage: .*--tags-only'   '^docker' 0 - -- "$PUB" --tags-only "$R" sha-1234567
run_case push-call-moves-no-tag      0 "$DIG_A" 'pushing it' '^(docker buildx imagetools create|gh )' 0 - -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-compare-transient       0 "$DIG_A" 'gh api compare .*attempts=2' '^docker buildx imagetools create' 2 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_FAILS=1 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-compare-fails           1 ''       'cannot ask GitHub whether' '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_FAILS=9 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-compare-401-permanent   1 ''       'permanent error' '^gh api [^ ]*/compare/' 1 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_FAILS=9 'GH_ERR=gh: Bad credentials (HTTP 401)' \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-compare-odd-status      1 ''       "answered 'weird', not ahead" '^docker buildx imagetools create' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=$OTHER" GH_STATUS=weird "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-label-not-a-commit-keeps 0 "$DIG_A" "carries org.opencontainers.image.revision='v1', not a commit" '^(docker buildx imagetools create|gh )' 0 \
  "sha-1234567=$DIG_A,26.04=$DIG_B,latest=$DIG_B" "REMOTE_REVISIONS=$DIG_B=v1" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
# Floating tags move only from refs/heads/main: a v* tag run publishes sha-<7> only.
run_case pub-tag-ref-no-floating     0 "$DIG_A" 'move only from refs/heads/main, not from refs/tags/v1.2.3' '^(docker buildx imagetools create|gh )' 0 "sha-1234567=$DIG_A" \
  PUBLISH_REF=refs/tags/v1.2.3 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
remote_is sha-1234567 "$DIG_A"; remote_is latest '<absent>'
run_case pub-other-branch-no-floating 0 "$DIG_A" 'move only from refs/heads/main' '^docker buildx imagetools create' 0 "sha-1234567=$DIG_A" \
  PUBLISH_REF=refs/heads/dev "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-no-ref                 2 ''       'PUBLISH_REF .* must be refs/heads' '^docker' 0 - PUBLISH_REF= \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-no-repo                2 ''       'PUBLISH_REPO .* must be <owner>/<name>' '^docker' 0 - PUBLISH_REPO= \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-key-only-needs-no-ref  0 "$DIG_A" 'pushing it' '^gh' 0 - PUBLISH_REF= PUBLISH_REPO= -- "$PUB" "$R" 26.04 sha-1234567

# --- the tag copy: only buildx's own ": not found" is permanent ---------------------
run_case pub-create-404-page-retried 0 "$DIG_A" 'attempt 1/3 failed .*404 page not found' '^docker buildx imagetools create' 3 "sha-1234567=$DIG_A" CREATE_FAILS=1 \
  'CREATE_ERR=ERROR: unexpected status from POST request to https://ghcr.io/v2/o/img/blobs/uploads/: 404 page not found' \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-create-not-found-stops 1 ''        'permanent error' '^docker buildx imagetools create' 1 "sha-1234567=$DIG_A" CREATE_FAILS=9 \
  "CREATE_ERR=ERROR: $R@$DIG_A: not found" "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest

# --- the title label: the local check is per image (a variant built without its
# own --label flags inherits base's, whose revision is the same commit) -----------
run_case pub-variant-inherited-title 1 ''       "has org.opencontainers.image.title='docker-ubuntu-base', want img" '^docker (push|tag)' 0 - \
  LOCAL_TITLE=docker-ubuntu-base -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-no-title               1 ''       "has org.opencontainers.image.title='', want img" '^docker (push|tag)' 0 - \
  LOCAL_TITLE= -- "$PUB" "$R" 26.04 sha-1234567
# --reuse-local: a GHCR 429 on the reuse pull is transient for that caller.
run_case reuse-pull-429-retried     0 "$DIG_B" 'pulled .*attempt 2/3' '^docker pull' 2 "sha-1234567=$DIG_B" PULL_FAILS=1 \
  'PULL_ERR=toomanyrequests: retry later' -- "$PUB" --reuse-local "$R" 26.04 sha-1234567

# --- read-back of a floating tag: a stale answer is read again, then fails --------
run_case pub-readback-lag-recovers  0 "$DIG_A" 'read back as .* \(read 3/3\)' '^sleep 5$' 4 "sha-1234567=$DIG_A" CREATE_LAG=2 \
  "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest
run_case pub-readback-knobs         1 ''       'after tagging and 2 reads' '^sleep 7$' 1 "sha-1234567=$DIG_A" CREATE_NOOP=1 \
  REGISTRY_READBACK_ATTEMPTS=2 REGISTRY_READBACK_WAIT=7 "PUBLISH_EXPECT_DIGEST=$DIG_A" -- "$PUB" --tags-only "$R" sha-1234567 26.04 latest

# --- knobs: checked under their own names, exit 2, nothing run ---------------------
for kv in REGISTRY_READ_ATTEMPTS=0 'REGISTRY_READ_WAITS=10 x' REGISTRY_READ_ATTEMPT_TIMEOUT=-1 REGISTRY_READ_KILL_GRACE=0 \
          REGISTRY_READBACK_ATTEMPTS=0 REGISTRY_READBACK_WAIT=x; do
  run_case "pub-knob-${kv%%=*}" 2 '' "${kv%%=*} must be" '^(docker|git)' 0 - "$kv" -- "$PUB" "$R" 26.04 sha-1234567
done
run_case pub-read-knob-applied      0 "$DIG_A" 'pushing it' '^timeout --kill-after=2 11 docker buildx imagetools inspect' 1 - \
  REGISTRY_READ_ATTEMPT_TIMEOUT=11 REGISTRY_READ_KILL_GRACE=2 -- "$PUB" "$R" 26.04 sha-1234567
for kv in DOCKER_PUSH_ATTEMPTS=0 'DOCKER_PUSH_WAITS=10 x' DOCKER_PUSH_ATTEMPT_TIMEOUT=x; do
  run_case "push-knob-${kv%%=*}" 2 '' "docker-push-retry: ${kv%%=*} must be" '^docker' 0 - "$kv" -- "$PUSH" "$R:26.04"
done
run_case pub-push-knob-exit-2       2 ''       'DOCKER_PUSH_ATTEMPTS must be' '^docker push' 0 - DOCKER_PUSH_ATTEMPTS=0 \
  -- "$PUB" "$R" 26.04 sha-1234567
# retry.sh exit 2 (usage or a knob it refuses) is exit 2 from remote_digest too: a
# copy of publish-image.sh next to a retry.sh that answers 2.
mkdir -p "$TMP/s"; cp "$PUB" "$TMP/s/publish-image.sh"
printf '#!/usr/bin/env bash\necho "retry: RETRY_ATTEMPTS must be 1-999" >&2\nexit 2\n' >"$TMP/s/retry.sh"; chmod +x "$TMP/s/retry.sh"
run_case pub-retry-usage-is-exit-2  2 ''       'refused its arguments or knobs' '^docker push' 0 - -- "$TMP/s/publish-image.sh" "$R" 26.04 sha-1234567

echo "docker-push-retry-test: $pass passed, $failn failed"
[ "$failn" -eq 0 ] && [ "$pass" -gt 0 ]
