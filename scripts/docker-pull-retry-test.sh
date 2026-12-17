#!/usr/bin/env bash
# Offline fixture tests for scripts/docker-pull-retry.sh (part of `make lint`).
# A stub `docker` first on PATH records every call and fails `docker pull` the
# first FAIL_PULLS times (error line: PULL_ERR, default "stub: pull failure N");
# `docker image inspect` succeeds only when PRESENT=1; the first HANG_PULLS pulls
# hang for 10 s (a real /bin/sleep) before answering. A
# stub `sleep` records its argument and returns at once, so the real default
# waits (10 30) are asserted without waiting. Each case asserts the exit code,
# the number of pull calls, the waits taken and a message, so a different guard
# firing (a usage error, the present-image arm) is not a pass.
# Usage: scripts/docker-pull-retry-test.sh [path-to-script]   (default: the real one)
set -euo pipefail

cd "$(dirname "$0")/.."
SCRIPT="${1:-scripts/docker-pull-retry.sh}"
[ -x "$SCRIPT" ] || { echo "HARNESS: $SCRIPT is not executable"; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
case "$1 ${2:-}" in
  "image inspect") [ "${PRESENT:-0}" = 1 ] ;;
  "pull --")
    n=$(grep -c '^pull ' "$STUB_LOG" || true)
    if [ "$n" -le "${HANG_PULLS:-0}" ]; then /bin/sleep 10; fi
    if [ "$n" -le "${FAIL_PULLS:-0}" ]; then echo "${PULL_ERR:-stub: pull failure $n}" >&2; exit 1; fi
    echo "stub: pulled $3" ;;
  *) echo "stub: unexpected docker $*" >&2; exit 99 ;;
esac
STUB
# shellcheck disable=SC2016 # the stub body is literal on purpose: it expands when the stub runs
printf '%s\n' '#!/usr/bin/env bash' 'printf "sleep %s\n" "$*" >>"$STUB_LOG"' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/docker" "$TMP/bin/sleep"
REF='example.invalid/tool:1.0@sha256:0000000000000000000000000000000000000000000000000000000000000000'

pass=0 failn=0
# case NAME WANT_RC WANT_PULLS WANT_SLEEPS WANT_MSG_REGEX  [VAR=VALUE ...] [-- ARGS...]
# WANT_SLEEPS: the sleep arguments in order, space-separated ('' = none).
case_() {
  local name="$1" want_rc="$2" want_pulls="$3" want_sleeps="$4" want_msg="$5"; shift 5
  local envs=() args=("$REF")
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "--" ]; then shift; args=("$@"); break; fi
    envs+=("$1"); shift
  done
  : >"$TMP/log"
  local out rc=0 pulls sleeps
  out="$(env -u DOCKER_PULL_ATTEMPTS -u DOCKER_PULL_WAITS -u DOCKER_PULL_ATTEMPT_TIMEOUT -u GITHUB_ACTIONS PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" \
         "${envs[@]}" "$SCRIPT" "${args[@]}" 2>&1)" || rc=$?
  pulls=$(grep -c '^pull -- ' "$TMP/log" || true)
  sleeps="$(sed -n 's/^sleep //p' "$TMP/log" | paste -sd' ' -)"
  if [ "$rc" = "$want_rc" ] && [ "$pulls" = "$want_pulls" ] && [ "$sleeps" = "$want_sleeps" ] \
     && grep -qE "$want_msg" <<<"$out"; then
    pass=$((pass + 1)); printf 'ok   %-28s rc=%s pulls=%s sleeps=[%s]\n' "$name" "$rc" "$pulls" "$sleeps"
  else
    failn=$((failn + 1))
    printf 'FAIL %-28s rc=%s pulls=%s sleeps=[%s] (want rc=%s pulls=%s sleeps=[%s] /%s/)\n%s\n' \
      "$name" "$rc" "$pulls" "$sleeps" "$want_rc" "$want_pulls" "$want_sleeps" "$want_msg" "$out"
  fi
}

case_ first-try          0 1 ''          'pulled .* \(attempt 1/3\)'
case_ fail2-then-ok      0 3 '10 30'     'pulled .* \(attempt 3/3\)'     FAIL_PULLS=2
case_ always-fail        1 3 '10 30'     'failed after 3 attempt\(s\)'   FAIL_PULLS=99
case_ always-fail-error  1 3 '10 30'     '^stub: pull failure 3$'         FAIL_PULLS=99
case_ attempts-5-last-repeats 1 5 '10 30 30 30' 'attempt 5/5 failed'     FAIL_PULLS=99 DOCKER_PULL_ATTEMPTS=5
case_ attempts-1         1 1 ''          'failed after 1 attempt\(s\)'   FAIL_PULLS=99 DOCKER_PULL_ATTEMPTS=1
case_ waits-custom       1 3 '0 0'       'failed after 3 attempt\(s\)'   FAIL_PULLS=99 DOCKER_PULL_WAITS=0
case_ waits-empty        0 2 '0'         'retrying in 0s'                FAIL_PULLS=1 DOCKER_PULL_WAITS=
# Permanent errors (a missing tag/digest) stop at once; transient ones (a 429, a
# timeout) are retried. PULL_ERR sets the stub's error line.
case_ permanent-not-found     3 1 ''     'permanent error \(no retry\)'  FAIL_PULLS=99 'PULL_ERR=Error response from daemon: manifest for x not found: manifest unknown'
case_ permanent-manifest-unknown 3 1 ''  '^manifest unknown: manifest unknown$' FAIL_PULLS=99 'PULL_ERR=manifest unknown: manifest unknown'
case_ permanent-case-insensitive 3 1 ''  'permanent error \(no retry\)'  FAIL_PULLS=99 'PULL_ERR=Error: NOT FOUND'
# Owner decision 2026-12-17: a registry rate limit (toomanyrequests) and an access
# refusal (denied/unauthorized) are permanent too.
case_ permanent-429-toomanyrequests 3 1 '' 'permanent error \(no retry\)' FAIL_PULLS=99 'PULL_ERR=toomanyrequests: 429 Too Many Requests'
# --retry-rate-limit (the GHCR reuse pull): a 429 is transient for that caller,
# while the other permanent errors still stop.
case_ rate-limit-retried-on-request 0 2 '10' 'pulled .* \(attempt 2/3\)' FAIL_PULLS=1 'PULL_ERR=toomanyrequests: 429 Too Many Requests' -- --retry-rate-limit "$REF"
case_ rate-limit-flag-denied-stops 3 1 ''  'permanent error \(no retry\)' FAIL_PULLS=99 'PULL_ERR=denied: requested access to the resource is denied' -- --retry-rate-limit "$REF"
case_ rate-limit-flag-no-ref  2 0 ''      'usage:'                        -- --retry-rate-limit
case_ permanent-denied        3 1 ''     'permanent error \(no retry\)'  FAIL_PULLS=99 'PULL_ERR=Error response from daemon: denied: requested access to the resource is denied'
case_ permanent-unauthorized  3 1 ''     'permanent error \(no retry\)'  FAIL_PULLS=99 'PULL_ERR=unauthorized: authentication required'
case_ transient-503-retries   1 3 '10 30' 'failed after 3 attempt\(s\)'  FAIL_PULLS=99 'PULL_ERR=received unexpected HTTP status: 503 Service Unavailable'
case_ transient-then-ok       0 2 '10'   'pulled .* \(attempt 2/3\)'    FAIL_PULLS=1 'PULL_ERR=net/http: TLS handshake timeout'
# A hung pull is killed by the per-attempt timeout and retried.
case_ hang-timed-out-retried  0 2 '10'   'attempt 1/3 failed \(exit 124\): attempt timed out after 1s' HANG_PULLS=1 DOCKER_PULL_ATTEMPT_TIMEOUT=1
case_ bad-attempt-timeout     2 0 ''     'DOCKER_PULL_ATTEMPT_TIMEOUT must be' DOCKER_PULL_ATTEMPT_TIMEOUT=x
case_ present-no-pull    0 0 ''          'present locally, no pull'      PRESENT=1 FAIL_PULLS=99
case_ bad-attempts       2 0 ''          'DOCKER_PULL_ATTEMPTS must be'  DOCKER_PULL_ATTEMPTS=0
case_ bad-waits          2 0 ''          'DOCKER_PULL_WAITS must be'     DOCKER_PULL_WAITS=x
case_ no-ref             2 0 ''          'usage:'                        --
case_ empty-ref          2 0 ''          'usage:'                        -- ''

echo "docker-pull-retry-test: $pass passed, $failn failed"
[ "$failn" -eq 0 ]
