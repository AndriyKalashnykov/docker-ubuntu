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
#   image inspect ... REF  prints LOCAL_DIGESTS (default REPO@DIG_A); with a
#                          revision-label format, LOCAL_REVISION (default REV)
#   tag A B                recorded only
#   pull -- REF            fails the first PULL_FAILS calls (PULL_ERR); image inspect
#                          of a repo@digest ref succeeds only when PRESENT=1
#   buildx imagetools inspect --format F REF   fails the first INSPECT_FAILS calls
#                          (INSPECT_ERR), then prints {"digest":D} or "ERROR: REF: not found";
#                          for the .Image format, a config whose revision label is
#                          REMOTE_REVISION (default REV; set empty = an empty label)
#   buildx imagetools create --tag REPO:TAG REPO@D   writes D for TAG (CREATE_NOOP=1:
#                          not; CREATE_LAG=N: only after N read-backs of that tag)
# A stub `git` answers `ls-remote origin REF REF^{}` with GIT_LS (default: REV for
# refs/heads/main), fails the first GIT_FAILS calls (GIT_ERR). publish-image.sh
# runs with PUBLISH_REVISION=REV and PUBLISH_REF=refs/heads/main unless a case says
# otherwise. Stub `sleep` and `timeout` record their arguments; `timeout` runs the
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
    case "$*" in *image.revision*) printf '%s\n' "${LOCAL_REVISION-$REV}"; exit 0 ;; esac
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
          printf '{"architecture":"amd64","config":{"Labels":{"org.opencontainers.image.revision":"%s"}}}\n' "${REMOTE_REVISION-$REV}"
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
        tag="${5##*:}" d="${6##*@}"
        if [ "${CREATE_NOOP:-0}" != 1 ]; then printf '%s' "$d" >"$REMOTE/$tag.pending"; fi ;;
      *) echo "stub: unexpected docker $*" >&2; exit 99 ;;
    esac ;;
  *) echo "stub: unexpected docker $*" >&2; exit 99 ;;
esac
STUB
cat >"$TMP/bin/git" <<'STUB'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >>"$STUB_LOG"
[ "$1" = -C ] && shift 2
[ "$1" = ls-remote ] || { echo "stub: unexpected git $*" >&2; exit 99; }
n=$(grep -c '^git ' "$STUB_LOG" || true)
if [ "$n" -le "${GIT_FAILS:-0}" ]; then echo "${GIT_ERR:-fatal: unable to access 'https://github.com/o/r/': Could not resolve host: github.com}" >&2; exit 128; fi
# GIT_LS: the remote's answer, "sha<TAB>ref" lines ('\t' and '\n' escapes); default: $3 at $REV
printf '%b' "${GIT_LS-$REV\t$3\n}"
STUB
cat >"$TMP/bin/timeout" <<'STUB'
#!/usr/bin/env bash
printf 'timeout %s\n' "$*" >>"$STUB_LOG"
if [ -n "${TIMEOUT_RC:-}" ]; then echo "stub: timed out" >&2; exit "$TIMEOUT_RC"; fi
shift 2
exec "$@"
STUB
# shellcheck disable=SC2016 # literal stub body
printf '%s\n' '#!/usr/bin/env bash' 'printf "sleep %s\n" "$*" >>"$STUB_LOG"' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/docker" "$TMP/bin/git" "$TMP/bin/timeout" "$TMP/bin/sleep"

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
        -u RETRY_WAITS -u RETRY_ATTEMPT_TIMEOUT -u RETRY_KILL_GRACE -u GITHUB_ACTIONS -u GITHUB_SHA -u GITHUB_REF \
        -u REGISTRY_READ_ATTEMPTS -u REGISTRY_READ_WAITS -u REGISTRY_READ_ATTEMPT_TIMEOUT -u REGISTRY_READ_KILL_GRACE \
        -u REGISTRY_READBACK_ATTEMPTS -u REGISTRY_READBACK_WAIT \
        PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" REMOTE="$TMP/remote" DIG_A="$DIG_A" REV="$REV" \
        PUBLISH_REVISION="$REV" PUBLISH_REF=refs/heads/main "${envs[@]}" "$@" 2>"$TMP/err")" || rc=$?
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
run_case pub-absent-pushes-key-once 0 "$DIG_A" 'is not in the registry: pushing it' '^docker push' 1 - \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
order="$(sed -n -e 's/^docker push -- //p' -e 's/^docker buildx imagetools create --tag \([^ ]*\) .*/\1/p' "$TMP/log" | paste -sd' ' -)"
[ "$order" = "$R:sha-1234567 $R:26.04 $R:latest" ] && { pass=$((pass + 1)); echo "ok     order: push sha, then tag 26.04, then latest"; } \
  || { failn=$((failn + 1)); echo "FAIL   order: $order"; }
remote_is sha-1234567 "$DIG_A"; remote_is 26.04 "$DIG_A"; remote_is latest "$DIG_A"
run_case pub-present-reuses         0 "$DIG_B" 'already published at .* NOT pushing' '^docker (push|tag|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B,26.04=$DIG_B,latest=$DIG_B" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-present-repoints-stale 0 "$DIG_B" 'pointing it at' '^docker buildx imagetools create --tag' 2 \
  "sha-1234567=$DIG_B,26.04=$DIG_A" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
remote_is 26.04 "$DIG_B"; remote_is latest "$DIG_B"
grep -q '^docker push' "$TMP/log" && { failn=$((failn + 1)); echo "FAIL   re-point case pushed"; } || { pass=$((pass + 1)); echo "ok     re-point case pushed nothing"; }
run_case pub-repoint-not-landed     1 ''       'after tagging and 3 reads, want' '^docker push' 0 \
  "sha-1234567=$DIG_B" CREATE_NOOP=1 -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-inspect-unauthorized   1 ''       'cannot read .*sha-1234567' '^docker push' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: unauthorized: authentication required' -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-inspect-notfound-and-denied 1 ''  'cannot read'              '^docker push' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: denied: not found or no access' -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-inspect-transient-then-absent 0 "$DIG_A" 'attempt 1/3 failed .*EOF' '^docker push' 1 - INSPECT_FAILS=1 \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-inspect-exhausted      1 ''       'failed after 3 attempt'   '^docker push' 0 - INSPECT_FAILS=9 \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-absent-tag-copy-fails 1 ''       'after tagging and 3 reads, want'      '^docker push' 1 - CREATE_NOOP=1 \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-push-denied-stops      1 ''       'permanent error'          '^docker push' 1 - PUSH_FAILS=9 'PUSH_ERR=denied' \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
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
run_case reuse-timeout-stops        1 ''       'attempt timed out'        '^docker (pull|tag)' 0 - TIMEOUT_RC=124 -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-pull-fails           1 ''       'docker pull .* failed after 3' '^docker pull' 3 "sha-1234567=$DIG_B" PULL_FAILS=9 \
  -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case reuse-usage                2 ''       'usage: .*--reuse-local'   '^docker' 0 - -- "$PUB" --reuse-local "$R" 26.04 sha-1234567 latest
run_case pub-usage                  2 ''       'usage:'                   '^docker' 0 - -- "$PUB" "$R" 26.04
run_case pub-bad-tag                2 ''       'is not a valid tag'       '^docker' 0 - -- "$PUB" "$R" 26.04 'sha 1' latest

# --- "absent" is only buildx's own answer (`ERROR: <ref>: not found`) ---------------
# A proxy/CDN "404 page not found" is NOT "absent": it is retried, and on exhaustion
# the run fails without pushing (reading it as absent would push a second sha-<7>).
run_case pub-404-page-not-found-not-absent 1 '' 'failed after 3 attempt' '^docker push' 0 - INSPECT_FAILS=9 \
  'INSPECT_ERR=ERROR: unexpected status from HEAD request to https://ghcr.io/v2/o/img/manifests/sha-1234567: 404 page not found' \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-manifest-unknown-is-absent 0 "$DIG_A" 'is not in the registry: pushing it' '^docker push' 1 - INSPECT_FAILS=1 \
  'INSPECT_ERR=ERROR: manifest unknown: manifest unknown' -- "$PUB" "$R" 26.04 sha-1234567

# --- the revision label: a reused sha-<7> must be this commit's build -------------
run_case pub-reuse-revision-mismatch 1 ''      'built from revision .fedcba98.*refusing to reuse' '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B" "REMOTE_REVISION=$OTHER" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-reuse-no-label         1 ''       'no org.opencontainers.image.revision label' '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B" REMOTE_REVISION= -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case reuse-local-revision-mismatch 1 ''    'refusing to reuse'        '^docker (pull|tag)' 0 \
  "sha-1234567=$DIG_B" "REMOTE_REVISION=$OTHER" -- "$PUB" --reuse-local "$R" 26.04 sha-1234567
run_case pub-local-label-missing    1 ''       "has org.opencontainers.image.revision='', want $REV" '^docker (push|tag)' 0 - \
  LOCAL_REVISION= -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-no-revision            2 ''       'PUBLISH_REVISION .* must be a full 40-hex' '^docker' 0 - PUBLISH_REVISION= \
  -- "$PUB" "$R" 26.04 sha-1234567
run_case pub-revision-from-github-sha 0 "$DIG_A" 'pushing it' '^docker push' 1 - PUBLISH_REVISION= "GITHUB_SHA=$REV" \
  -- "$PUB" "$R" 26.04 sha-1234567

# --- floating tags move only when this commit is the ref's remote head ------------
run_case pub-not-head-keeps-floating 0 "$DIG_A" "no longer the head of refs/heads/main: NOT moving 26.04 latest" \
  '^docker (push|buildx imagetools create)' 1 - "GIT_LS=$OTHER\\trefs/heads/main\\n" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
remote_is sha-1234567 "$DIG_A"; remote_is 26.04 '<absent>'; remote_is latest '<absent>'
run_case pub-not-head-gha-warning   0 "$DIG_B" '^::warning title=publish::.*NOT moving 26.04 latest' '^docker (push|buildx imagetools create)' 0 \
  "sha-1234567=$DIG_B,26.04=$DIG_A,latest=$DIG_A" GITHUB_ACTIONS=true "GIT_LS=$OTHER\\trefs/heads/main\\n" \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
remote_is 26.04 "$DIG_A"; remote_is latest "$DIG_A"
run_case pub-ref-gone-keeps-floating 0 "$DIG_A" "is at '<absent>' on the remote" '^docker buildx imagetools create' 0 - \
  GIT_LS= -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-annotated-tag-peeled   0 "$DIG_A" 'refs/tags/v1.2.3 is at .0123456789abcdef' '^docker buildx imagetools create' 2 - \
  PUBLISH_REF=refs/tags/v1.2.3 "GIT_LS=$OTHER\\trefs/tags/v1.2.3\\n$REV\\trefs/tags/v1.2.3^{}\\n" \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
grep -qF "ls-remote origin refs/tags/v1.2.3 refs/tags/v1.2.3^{}" "$TMP/log" && { pass=$((pass + 1)); echo "ok     ls-remote asks for the ref and its peeled ^{}"; } \
  || { failn=$((failn + 1)); echo "FAIL   ls-remote argv"; cat "$TMP/log"; }
run_case pub-lightweight-tag-head   0 "$DIG_A" 'pointing it at' '^docker buildx imagetools create' 2 - \
  PUBLISH_REF=refs/tags/v1.2.3 "GIT_LS=$REV\\trefs/tags/v1.2.3\\n" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-ls-remote-transient    0 "$DIG_A" 'git ls-remote .*attempts=2' '^docker buildx imagetools create' 2 - GIT_FAILS=1 \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-ls-remote-fails        1 ''       'cannot read refs/heads/main from the remote' '^docker buildx imagetools create' 0 - GIT_FAILS=9 \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-no-ref                 2 ''       'PUBLISH_REF .* must be refs/heads' '^docker' 0 - PUBLISH_REF= \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-key-only-needs-no-ref  0 "$DIG_A" 'pushing it' '^git' 0 - PUBLISH_REF= -- "$PUB" "$R" 26.04 sha-1234567

# --- read-back of a floating tag: a stale answer is read again, then fails --------
run_case pub-readback-lag-recovers  0 "$DIG_A" 'read back as .* \(read 3/3\)' '^sleep 5$' 4 - CREATE_LAG=2 \
  -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
run_case pub-readback-knobs         1 ''       'after tagging and 2 reads' '^sleep 7$' 1 - CREATE_NOOP=1 \
  REGISTRY_READBACK_ATTEMPTS=2 REGISTRY_READBACK_WAIT=7 -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest

# --- knobs: checked under their own names, exit 2, nothing run ---------------------
for kv in REGISTRY_READ_ATTEMPTS=0 'REGISTRY_READ_WAITS=10 x' REGISTRY_READ_ATTEMPT_TIMEOUT=-1 REGISTRY_READ_KILL_GRACE=0 \
          REGISTRY_READBACK_ATTEMPTS=0 REGISTRY_READBACK_WAIT=x; do
  run_case "pub-knob-${kv%%=*}" 2 '' "${kv%%=*} must be" '^(docker|git)' 0 - "$kv" -- "$PUB" "$R" 26.04 sha-1234567 26.04 latest
done
run_case pub-read-knob-applied      0 "$DIG_A" 'pushing it' '^timeout --kill-after=2 11 docker buildx imagetools inspect' 3 - \
  REGISTRY_READ_ATTEMPT_TIMEOUT=11 REGISTRY_READ_KILL_GRACE=2 -- "$PUB" "$R" 26.04 sha-1234567 26.04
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
