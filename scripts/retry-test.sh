#!/usr/bin/env bash
# shellcheck disable=SC2015 # every "A && { count; echo; } || { count; echo; }" here has a B that always succeeds
# Offline fixture tests for scripts/retry.sh (part of `make lint`).
# A stub command `flaky` (first on PATH) fails its first FAIL_N calls with exit
# FAIL_RC and the stderr line FAIL_ERR (default "stub: failure N"), writing
# OUT_FAIL to stdout on a failing call and OUT_OK on the succeeding one. Stub
# `sleep` and `timeout` record their arguments; `timeout` returns TIMEOUT_RC for
# its first TIMEOUT_FAILS calls without running the command (after really sleeping
# its duration argument, as a timed-out attempt does; TIMEOUT_SLEEP=0: at once),
# then runs it. Each
# case asserts the exit code, the calls, the waits, that the helper wrote NOTHING
# to stdout, and the messages that must (and must not) appear, so a different guard
# firing is not a pass.
# Usage: scripts/retry-test.sh [path-to-retry.sh]   (default: the real one)
set -euo pipefail

cd "$(dirname "$0")/.."
SCRIPT="${1:-scripts/retry.sh}"
[ -x "$SCRIPT" ] || { echo "HARNESS: $SCRIPT is not executable"; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
cat >"$TMP/bin/flaky" <<'STUB'
#!/usr/bin/env bash
printf 'flaky %s\n' "$*" >>"$STUB_LOG"
n=$(grep -c '^flaky' "$STUB_LOG" || true)
echo "seen attempt ${RETRY_ATTEMPT:-?}/${RETRY_ATTEMPTS:-?}" >&2
if [ "$n" -le "${FAIL_N:-0}" ]; then
  printf '%s' "${OUT_FAIL:-}"
  if [ -n "${FAIL_SLEEP:-}" ]; then command -p sleep "$FAIL_SLEEP"; fi
  echo "${FAIL_ERR:-stub: failure $n}" >&2
  exit "${FAIL_RC:-1}"
fi
printf '%s' "${OUT_OK:-}"
STUB
cat >"$TMP/bin/timeout" <<'STUB'
#!/usr/bin/env bash
printf 'timeout %s\n' "$*" >>"$STUB_LOG"
n=$(grep -c '^timeout' "$STUB_LOG" || true)
if [ "$n" -le "${TIMEOUT_FAILS:-0}" ]; then
  if [ "${TIMEOUT_SLEEP:-1}" = 1 ]; then command -p sleep "$2"; fi
  echo "stub: timed out" >&2; exit "${TIMEOUT_RC:-124}"
fi
shift 2
exec "$@"
STUB
# shellcheck disable=SC2016 # literal stub body
printf '%s\n' '#!/usr/bin/env bash' 'printf "sleep %s\n" "$*" >>"$STUB_LOG"' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/flaky" "$TMP/bin/timeout" "$TMP/bin/sleep"

pass=0 failn=0
# case_ NAME RC CALLS SLEEPS WANT_ERE NOT_ERE [VAR=VALUE ...] -- ARGS...
#   CALLS: number of flaky calls; SLEEPS: sleep args in order ('' = none);
#   WANT_ERE must match the helper's stderr; NOT_ERE ('' = none) must not.
case_() {
  local name="$1" want_rc="$2" want_calls="$3" want_sleeps="$4" want="$5" not="$6"; shift 6
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  : >"$TMP/log"
  local so rc=0 calls sleeps ok=1
  so="$(env -u RETRY_ATTEMPTS -u RETRY_WAITS -u RETRY_ATTEMPT_TIMEOUT -u RETRY_KILL_GRACE -u GITHUB_ACTIONS \
        PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" "${envs[@]}" "$SCRIPT" "$@" 2>"$TMP/err")" || rc=$?
  calls=$(grep -c '^flaky' "$TMP/log" || true)
  sleeps="$(sed -n 's/^sleep //p' "$TMP/log" | paste -sd' ' -)"
  [ "$rc" = "$want_rc" ] || ok=0
  [ "$calls" = "$want_calls" ] || ok=0
  [ "$sleeps" = "$want_sleeps" ] || ok=0
  [ -z "$so" ] || ok=0
  grep -qE -- "$want" "$TMP/err" || ok=0
  if [ -n "$not" ] && grep -qE -- "$not" "$TMP/err"; then ok=0; fi
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1)); printf 'ok   %-30s rc=%s calls=%s sleeps=[%s]\n' "$name" "$rc" "$calls" "$sleeps"
  else
    failn=$((failn + 1))
    printf 'FAIL %-30s rc=%s calls=%s sleeps=[%s] stdout=[%s] (want rc=%s calls=%s sleeps=[%s] /%s/ not /%s/)\n' \
      "$name" "$rc" "$calls" "$sleeps" "$so" "$want_rc" "$want_calls" "$want_sleeps" "$want" "$not"
    sed 's/^/     | /' "$TMP/err"
  fi
}

C=(-- -- flaky arg)
case_ first-try              0 1 ''          'succeeded \(attempt 1/3\) attempts=1' 'retrying' "${C[@]}"
case_ transient-then-ok      0 3 '10 30'     'succeeded \(attempt 3/3\) attempts=3' '::warning' FAIL_N=2 "${C[@]}"
case_ exhausted              1 3 '10 30'     'failed after 3 attempt\(s\)'          'permanent' FAIL_N=99 "${C[@]}"
case_ exhausted-lists-each   1 3 '10 30'     '^  attempt 1/3: exit 1: stub: failure 1$' '' FAIL_N=99 "${C[@]}"
case_ exhausted-last-each    1 3 '10 30'     '^  attempt 3/3: exit 1: stub: failure 3$' '' FAIL_N=99 "${C[@]}"
case_ attempts-5-last-repeats 1 5 '10 30 30 30' 'attempt 5/5 failed'           '' FAIL_N=99 RETRY_ATTEMPTS=5 "${C[@]}"
case_ attempts-1             1 1 ''          'failed after 1 attempt\(s\)'          'retrying' FAIL_N=99 RETRY_ATTEMPTS=1 "${C[@]}"
case_ waits-empty            0 2 '0'         'retrying in 0s'                       '' FAIL_N=1 RETRY_WAITS= "${C[@]}"
case_ waits-custom           1 3 '7 7'       'retrying in 7s'                       '' FAIL_N=99 RETRY_WAITS=7 "${C[@]}"
case_ attempt-env-exported   0 2 '10'        '^seen attempt 2/3$'                   '' FAIL_N=1 "${C[@]}"
# Permanent errors stop at once (exit 3, no wait); matching is on stderr only.
case_ permanent-stops        3 1 ''          'permanent error \(no retry\), attempt 1/3: denied: requested access' 'retrying' \
      FAIL_N=99 'FAIL_ERR=denied: requested access to the resource is denied' -- --permanent 'denied|unauthorized' -- flaky
case_ permanent-case-insens  3 1 ''          'permanent error'                      '' \
      FAIL_N=99 'FAIL_ERR=Error: UNAUTHORIZED' -- --permanent 'denied|unauthorized' -- flaky
case_ permanent-not-in-stdout 1 3 '10 30'    'failed after 3 attempt'               'permanent' \
      FAIL_N=99 'OUT_FAIL=denied in stdout only' -- --permanent 'denied' -- flaky
case_ transient-not-permanent 0 2 '10'       'attempts=2'                           'permanent' \
      FAIL_N=1 'FAIL_ERR=Head "https://ghcr.io/v2/x/blobs/sha256:00": EOF' -- --permanent 'denied|unauthorized' -- flaky
case_ exit-127-permanent     3 1 ''          'exit 127'                             'retrying' FAIL_N=99 FAIL_RC=127 "${C[@]}"
case_ exit-126-permanent     3 1 ''          'exit 126'                             'retrying' FAIL_N=99 FAIL_RC=126 "${C[@]}"
# --expect: a failure that is an answer ("not found") stops at once with exit 4 and
# no error annotation; --permanent wins when both match.
case_ expect-answer-exit-4   4 1 ''          'answered \(exit 1\): ERROR: x:t: not found \(expected answer, no retry\)' '::error|retrying|permanent' \
      GITHUB_ACTIONS=true FAIL_N=99 'FAIL_ERR=ERROR: x:t: not found' -- --expect 'not found|manifest unknown' -- flaky
case_ permanent-beats-expect 3 1 ''          'permanent error'                      'expected answer' \
      FAIL_N=99 'FAIL_ERR=denied: not found or no access' -- --permanent 'denied' --expect 'not found' -- flaky
case_ expect-no-match-retries 1 3 '10 30'    'failed after 3 attempt'               'expected answer' \
      FAIL_N=99 -- --expect 'not found' -- flaky
case_ bad-expect-ere         2 0 ''          '--expect is not a valid ERE'          '' -- --expect '(' -- flaky
# --stdout: the file is truncated before every attempt and holds the last one's output.
case_ stdout-truncated       0 2 '10'        'attempts=2'                           '' \
      FAIL_N=1 'OUT_FAIL=junk junk junk' 'OUT_OK={}' -- --stdout "$TMP/out.json" -- flaky
got="$(cat "$TMP/out.json")"
if [ "$got" = '{}' ]; then pass=$((pass + 1)); echo "ok   stdout-file-is-last-attempt    [$got]"
else failn=$((failn + 1)); echo "FAIL stdout-file-is-last-attempt    got [$got], want [{}]"; fi
case_ stdout-to-stderr-without-flag 0 1 ''   '^payload$'                            '' 'OUT_OK=payload
' "${C[@]}"
# Per-attempt timeout: timeout(1) wraps every attempt; 124 and 137 are transient.
# "timed out" only when the attempt ran its full limit (the stub really sleeps it).
case_ timeout-124-retried    0 1 '10'        'attempt 1/3 failed \(exit 124\): attempt timed out after 1s' 'permanent' \
      RETRY_ATTEMPT_TIMEOUT=1 TIMEOUT_FAILS=1 "${C[@]}"
grep -qx 'timeout --kill-after=30 1 flaky arg' "$TMP/log" && { pass=$((pass + 1)); echo "ok   timeout-argv                   [--kill-after=30 1]"; } \
  || { failn=$((failn + 1)); echo "FAIL timeout-argv"; cat "$TMP/log"; }
case_ timeout-137-retried    0 1 '10'        'failed \(exit 137\): attempt timed out' 'permanent' \
      RETRY_ATTEMPT_TIMEOUT=1 TIMEOUT_FAILS=1 TIMEOUT_RC=137 "${C[@]}"
# A 124/137 well inside the limit is not a timeout: the command's own exit 124, or
# an early KILL (stub timeout answering at once), keep their own last line.
case_ own-124-not-a-timeout  0 2 '10'        'attempt 1/3 failed \(exit 124\): stub: failure 1$' 'timed out' \
      RETRY_ATTEMPT_TIMEOUT=60 FAIL_N=1 FAIL_RC=124 "${C[@]}"
# Round 5 Q3: an own 124 half a second before the limit. A whole-second clock
# (SECONDS) calls it "timed out" whenever a second boundary falls inside the
# attempt (about half the runs); the millisecond clock never does. Run 6 times.
for r in 1 2 3 4 5 6; do
  case_ "own-124-near-limit-$r" 0 2 '10'   'attempt 1/3 failed \(exit 124\): stub: failure 1$' 'timed out' \
        RETRY_ATTEMPT_TIMEOUT=1 FAIL_N=1 FAIL_RC=124 FAIL_SLEEP=0.5 "${C[@]}"
done
case_ early-137-not-a-timeout 0 1 '10'       'attempt 1/3 failed \(exit 137\): stub: timed out$' 'attempt timed out' \
      RETRY_ATTEMPT_TIMEOUT=60 TIMEOUT_FAILS=1 TIMEOUT_RC=137 TIMEOUT_SLEEP=0 "${C[@]}"
# 0 = no limit, but still under timeout(1) (`timeout 0`): it leads the attempt's
# process group, which the signal handler kills whole.
case_ no-timeout-when-0      0 1 ''          'attempts=1'                           '' RETRY_ATTEMPT_TIMEOUT=0 "${C[@]}"
grep -qx 'timeout --kill-after=30 0 flaky arg' "$TMP/log" && { pass=$((pass + 1)); echo "ok   no-limit-argv                  [--kill-after=30 0]"; } \
  || { failn=$((failn + 1)); echo "FAIL no-limit-argv"; cat "$TMP/log"; }
case_ default-timeout-600    0 1 ''          'attempts=1'                           '' "${C[@]}"
grep -qx 'timeout --kill-after=30 600 flaky arg' "$TMP/log" && { pass=$((pass + 1)); echo "ok   default-timeout-argv           [--kill-after=30 600]"; } \
  || { failn=$((failn + 1)); echo "FAIL default-timeout-argv"; cat "$TMP/log"; }
# Visibility: under GitHub Actions every retry is a ::warning, a final failure an ::error.
case_ gha-warning-per-retry  0 2 '10'        '^::warning title=retry::flaky attempt 1/3: stub: failure 1$' '::error' \
      GITHUB_ACTIONS=true FAIL_N=1 "${C[@]}"
case_ gha-error-on-exhaust   1 2 '10'        '^::error title=retry::flaky: failed after 2 attempt' '' \
      GITHUB_ACTIONS=true FAIL_N=99 RETRY_ATTEMPTS=2 "${C[@]}"
case_ gha-escapes-percent    0 2 '10'        '::warning title=retry::flaky attempt 1/3: 50%25 done' '' \
      GITHUB_ACTIONS=true FAIL_N=1 'FAIL_ERR=50% done' "${C[@]}"
case_ gha-escapes-cr-lf      0 2 '10'        '::warning title=retry::a%0Db%0Ac attempt 1/3' '' \
      GITHUB_ACTIONS=true FAIL_N=1 -- --name $'a\rb\nc' -- flaky
case_ no-gha-no-annotation  0 2 '10'        'attempts=2'                           '::warning' FAIL_N=1 "${C[@]}"
case_ name-label             0 1 ''          '^docker push x: succeeded'            '' -- --name 'docker push x' -- flaky
# --title replaces the annotation title (the CI self-test's own title), both kinds.
case_ title-warning          0 2 '10'        '^::warning title=retry-selftest::flaky attempt 1/3' '::warning title=retry::' \
      GITHUB_ACTIONS=true FAIL_N=1 -- --title retry-selftest -- flaky
case_ title-error            1 1 ''          '^::error title=retry-selftest::flaky: failed after 1' 'title=retry::' \
      GITHUB_ACTIONS=true FAIL_N=99 RETRY_ATTEMPTS=1 -- --title retry-selftest -- flaky
case_ bad-title              2 0 ''          'usage:'                               '' -- --title 'a b' -- flaky
# stdin reaches the command (a background job would get /dev/null).
printf 'from-stdin\n' >"$TMP/in"
case_ stdin-passed           0 0 ''          '^from-stdin$'                         '' -- -- bash -c 'cat >&2' <"$TMP/in"
# Usage and tunables: exit 2, nothing run.
case_ bad-attempts-0         2 0 ''          'RETRY_ATTEMPTS must be'               '' RETRY_ATTEMPTS=0 "${C[@]}"
case_ bad-attempts-1000      2 0 ''          'RETRY_ATTEMPTS must be'               '' RETRY_ATTEMPTS=1000 "${C[@]}"
case_ bad-waits              2 0 ''          'RETRY_WAITS must be'                  '' RETRY_WAITS='10 x' "${C[@]}"
case_ bad-timeout            2 0 ''          'RETRY_ATTEMPT_TIMEOUT must be'        '' RETRY_ATTEMPT_TIMEOUT=-1 "${C[@]}"
case_ bad-kill-grace-0       2 0 ''          'RETRY_KILL_GRACE must be'             '' RETRY_KILL_GRACE=0 "${C[@]}"
case_ kill-grace-knob        0 1 ''          'attempts=1'                           '' RETRY_KILL_GRACE=5 RETRY_ATTEMPT_TIMEOUT=7 "${C[@]}"
grep -qx 'timeout --kill-after=5 7 flaky arg' "$TMP/log" && { pass=$((pass + 1)); echo "ok   kill-grace-argv                [--kill-after=5 7]"; } \
  || { failn=$((failn + 1)); echo "FAIL kill-grace-argv"; cat "$TMP/log"; }
case_ bad-ere                2 0 ''          'not a valid ERE'                      '' -- --permanent '(' -- flaky
case_ no-dashdash            2 0 ''          'usage:'                               '' -- flaky
case_ no-command             2 0 ''          'usage:'                               '' -- --
case_ unknown-option         2 0 ''          'usage:'                               '' -- --bogus -- flaky

# --- The REAL timeout(1) and real signals (no stubs on PATH) ----------------------
# Each attempt's command is `bash -c 'sleep 30.<tag> & sleep 20.<tag>'`: a child AND
# a background grandchild, told apart from every other process by the tag. The suite
# runs once per timeout(1) implementation found: the default `timeout` on PATH
# (uutils coreutils 0.10.0 on Ubuntu 26.04) and GNU coreutils' (as `gnutimeout` on
# Ubuntu 26.04, through a PATH shim named timeout; or the default when it is GNU),
# and prints each one's `timeout --version`. Under BOTH, a TERM-ignoring
# grandchild survives when the direct child exits on the TERM (no KILL is sent):
# case 6 measures that hazard on the bare timeout(1) as its positive control, then
# requires retry.sh's sweep to end the attempt anyway.
REALPATH="$PATH"
# shellcheck disable=SC2009 # pgrep -f would match the probing shell itself; whole-line ps match
alive() { ps -eo args= | grep -cE "^(sleep (30|20|4)\.$1|sh -c trap '' TERM; sleep (30|4)\.$1|timeout --kill-after=[0-9]+ [0-9]+ bash -c .*sleep 30\.$1.*)\$" || true; }
# wait_for TAG: up to 5 s for the attempt's grandchild to be running.
wait_for() { local _k; for _k in $(seq 50); do [ "$(alive "$1")" -ge 2 ] && return 0; /bin/sleep 0.1; done; return 1; }
# bwait PID SECS: wait at most SECS for PID (a child of this shell); brc = its exit
# status, or 255 after KILLing it when it overran (a hang is a FAIL, not a stuck test).
bwait() {
  local _k
  for _k in $(seq $(( $2 * 10 ))); do
    if [ "$(ps -o stat= -p "$1" 2>/dev/null | cut -c1)" != S ] && [ "$(ps -o stat= -p "$1" 2>/dev/null | cut -c1)" != R ]; then
      brc=0; wait "$1" || brc=$?; return 0
    fi
    /bin/sleep 0.1
  done
  kill -KILL "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; brc=255
}
# reap TAG: KILL whatever a failed case left behind (tagged processes only).
reap() { pkill -KILL -f "^(sleep (30|20|4)\.$1|sh -c trap '' TERM; sleep (30|4)\.$1|timeout .*\.$1)" 2>/dev/null || true; }
real_check() { # real_check NAME CONDITION...
  local n="$1"; shift
  if "$@"; then pass=$((pass + 1)); echo "ok   $n"; else failn=$((failn + 1)); echo "FAIL $n"; sed 's/^/     | /' "$TMP/err"; fi
}
# A copy of the helper whose wrapper writes the pid file 3 s late: the window in
# which a signal finds no pid file (on_signal's poll-then-TERM-the-wrapper path).
mkdir -p "$TMP/slow"
# shellcheck disable=SC2016 # the wrapper's literal $t/$0
sed 's|^printf "%s" "\$t" >"\$0"$|sleep 3; printf "%s" "$t" >"$0"|' "$SCRIPT" >"$TMP/slow/retry.sh"
chmod +x "$TMP/slow/retry.sh"
# shellcheck disable=SC2016 # the wrapper's literal $t/$0
grep -qx 'sleep 3; printf "%s" "$t" >"$0"' "$TMP/slow/retry.sh" || { echo "HARNESS: the slow-pid-file copy did not change the wrapper"; exit 1; }
# A copy whose wrapper sleeps 3 s BEFORE it forks timeout(1): a TERM that reaches
# the wrapper then finds no `t` yet; the wrapper must remember it and forward it
# right after the fork.
mkdir -p "$TMP/prefork"
# shellcheck disable=SC2016 # the wrapper's literal "$@"
sed 's|^"\$@" <&0 &$|sleep 3; "$@" <\&0 \&|' "$SCRIPT" >"$TMP/prefork/retry.sh"
chmod +x "$TMP/prefork/retry.sh"
# shellcheck disable=SC2016 # the wrapper's literal "$@"
grep -qx 'sleep 3; "$@" <&0 &' "$TMP/prefork/retry.sh" || { echo "HARNESS: the pre-fork-delay copy did not change the wrapper"; exit 1; }

impls=("")
mkdir -p "$TMP/gnu"
if timeout --version 2>/dev/null | head -1 | grep -q 'GNU coreutils'; then :
elif g="$(command -v gnutimeout)"; then ln -s "$g" "$TMP/gnu/timeout"; impls+=("$TMP/gnu")
fi
real_suite() { # real_suite SHIMDIR ('' = the default timeout)
  local P="${1:+$1:}$REALPATH" impl tag rc el rpid
  impl="$(PATH="$P" timeout --version 2>/dev/null | head -1)"
  echo "---- real timeout(1): $impl ($(PATH="$P" command -v timeout))"
  tag="$$$RANDOM"
  # 1) RETRY_ATTEMPT_TIMEOUT=1: the attempt's whole group is killed (the grandchild
  #    `sleep 30` too, or tee would wait 30 s for its pipe), rc 1 in well under 5 s.
  t0=$(date +%s)
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPTS=1 RETRY_ATTEMPT_TIMEOUT=1 \
    "$SCRIPT" -- bash -c "sleep 30.$tag & sleep 20.$tag" 2>"$TMP/err" &
  rpid=$!; bwait "$rpid" 15; rc=$brc; el=$(( $(date +%s) - t0 ))
  real_check "real-timeout-kills-group rc=$rc in ${el}s (want 1, < 5 s)" test "$rc" = 1 -a "$el" -lt 5
  real_check "real-timeout-message" grep -q 'attempt 1/1 failed (exit 124): attempt timed out after 1s' "$TMP/err"
  real_check "real-timeout-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  reap "$tag"
  # (tags are digits only: `sleep 30.<tag>` must stay a valid duration)
  # 2) The same with a grandchild that IGNORES TERM: timeout TERMs the group, KILLs
  #    only what its --kill-after reaches (uutils: its direct child); the wrapper's
  #    sweep must KILL the rest, or tee never sees EOF and the attempt hangs.
  tag="${tag}7"
  t0=$(date +%s)
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPTS=1 RETRY_ATTEMPT_TIMEOUT=1 RETRY_KILL_GRACE=1 \
    "$SCRIPT" -- bash -c "(trap '' TERM; : >'$TMP/gc.$tag'; exec sleep 30.$tag) & sleep 20.$tag" 2>"$TMP/err" &
  rpid=$!; bwait "$rpid" 15; rc=$brc; el=$(( $(date +%s) - t0 ))
  real_check "term-ignoring-grandchild rc=$rc in ${el}s (want 1, < 6 s)" test "$rc" = 1 -a "$el" -lt 6
  real_check "term-ignoring-grandchild-ran (positive control)" test -e "$TMP/gc.$tag"
  real_check "term-ignoring-grandchild-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  reap "$tag"
  # 3) SIGTERM to retry.sh mid-attempt: the attempt's group is stopped, nothing is
  #    orphaned, exit 143 at once (not after the 600 s attempt timeout).
  tag="${tag}1"
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPT_TIMEOUT=600 \
    "$SCRIPT" -- bash -c "sleep 30.$tag & sleep 20.$tag" 2>"$TMP/err" &
  rpid=$!
  if wait_for "$tag"; then
    t0=$(date +%s); kill -TERM "$rpid"; bwait "$rpid" 10; rc=$brc; el=$(( $(date +%s) - t0 ))
    real_check "sigterm-exits-143 rc=$rc in ${el}s (want 143, < 5 s)" test "$rc" = 143 -a "$el" -lt 5
    real_check "sigterm-message" grep -q 'interrupted by SIGTERM during attempt 1/3' "$TMP/err"
    /bin/sleep 0.5
    real_check "sigterm-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  else
    failn=$((failn + 1)); echo "FAIL sigterm: HARNESS: the attempt never started"; kill -TERM "$rpid" 2>/dev/null || true; bwait "$rpid" 5
  fi
  reap "$tag"
  # 4) Ctrl-C: SIGINT to retry.sh's whole process group (its own session here, with
  #    SIGINT reset to default: a background job of this script starts with it
  #    ignored). The attempt is in timeout's group, so only the handler can stop it.
  tag="${tag}2"
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPT_TIMEOUT=600 \
    setsid python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
    "$SCRIPT" -- bash -c "sleep 30.$tag & sleep 20.$tag" 2>"$TMP/err" &
  rpid=$!
  if wait_for "$tag"; then
    t0=$(date +%s); kill -INT -- "-$rpid"; bwait "$rpid" 10; rc=$brc; el=$(( $(date +%s) - t0 ))
    real_check "group-sigint-exits-130 rc=$rc in ${el}s (want 130, < 5 s)" test "$rc" = 130 -a "$el" -lt 5
    /bin/sleep 0.5
    real_check "group-sigint-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  else
    failn=$((failn + 1)); echo "FAIL sigint: HARNESS: the attempt never started"; kill -TERM "$rpid" 2>/dev/null || true; bwait "$rpid" 5
  fi
  reap "$tag"
  # 5) SIGTERM before the pid file exists (the slow copy writes it 3 s late): the
  #    handler polls 1 s, then TERMs the wrapper, which forwards TERM to the group
  #    once it knows it. rc 143 well before the 600 s attempt timeout, no orphan.
  tag="${tag}3"
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPT_TIMEOUT=600 \
    "$TMP/slow/retry.sh" -- bash -c "sleep 30.$tag & sleep 20.$tag" 2>"$TMP/err" &
  rpid=$!
  if wait_for "$tag"; then
    t0=$(date +%s); kill -TERM "$rpid"; bwait "$rpid" 12; rc=$brc; el=$(( $(date +%s) - t0 ))
    real_check "sigterm-before-pidfile rc=$rc in ${el}s (want 143, < 8 s)" test "$rc" = 143 -a "$el" -lt 8
    /bin/sleep 0.5
    real_check "sigterm-before-pidfile-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  else
    failn=$((failn + 1)); echo "FAIL sigterm-before-pidfile: HARNESS: the attempt never started"; kill -TERM "$rpid" 2>/dev/null || true; bwait "$rpid" 5
  fi
  reap "$tag"
  # 6) The measured hazard, exactly: the direct child (bash -c) exits on the TERM,
  #    a grandchild (sh -c with TERM ignored) survives, and timeout(1) returns
  #    without any KILL, so a reader of the pipe waits for the grandchild.
  #    Positive control on the BARE timeout(1): `| cat` is held >= 3 s by a 4 s
  #    grandchild (else this case would not discriminate under this
  #    implementation). Then the same shape under retry.sh: rc 1 within the limit,
  #    nothing left.
  tag="${tag}4"
  t0=$(date +%s)
  PATH="$P" timeout -k 2 1 bash -c "sh -c \"trap '' TERM; sleep 4.$tag\" & sleep 4.$tag" 2>/dev/null | cat || true
  el=$(( $(date +%s) - t0 ))
  real_check "bare-timeout-leaves-term-ignoring-grandchild held the pipe ${el}s (want >= 3: the hazard exists here)" test "$el" -ge 3
  reap "$tag"
  tag="${tag}5"
  t0=$(date +%s)
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPTS=1 RETRY_ATTEMPT_TIMEOUT=1 RETRY_KILL_GRACE=2 \
    "$SCRIPT" -- bash -c "sh -c \"trap '' TERM; sleep 30.$tag\" & sleep 30.$tag" 2>"$TMP/err" &
  rpid=$!; bwait "$rpid" 15; rc=$brc; el=$(( $(date +%s) - t0 ))
  real_check "measured-shape-under-retry rc=$rc in ${el}s (want 1, < 6 s)" test "$rc" = 1 -a "$el" -lt 6
  real_check "measured-shape-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  reap "$tag"
  # 7) An early KILL (the command KILLs timeout(1) itself, 0 s into a 5 s limit):
  #    reported with its own exit 137 and the command's REAL last line, not as a
  #    timeout and not as bash's "Killed" job notice.
  t0=$(date +%s)
  # shellcheck disable=SC2016 # $PPID expands in the child bash (timeout's pid)
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPTS=1 RETRY_ATTEMPT_TIMEOUT=5 \
    "$SCRIPT" -- bash -c 'echo "real last error line" >&2; kill -KILL "$PPID"; sleep 1' 2>"$TMP/err" &
  rpid=$!; bwait "$rpid" 10; rc=$brc; el=$(( $(date +%s) - t0 ))
  real_check "early-kill rc=$rc in ${el}s (want 1, < 5 s)" test "$rc" = 1 -a "$el" -lt 5
  real_check "early-kill-reports-real-last-line" grep -qx '  attempt 1/1: exit 137: real last error line' "$TMP/err"
  real_check "early-kill-no-job-notice-no-timeout" test "$(grep -cE 'Killed|timed out' "$TMP/err" || true)" = 0
  # 8) SIGTERM before the wrapper has forked timeout(1) (the pre-fork copy sleeps
  #    3 s first): on_signal's 1 s poll finds no pid file and TERMs the wrapper,
  #    whose trap runs with no `t`; the remembered TERM must reach the group right
  #    after the fork. rc 143 well before the 600 s limit, nothing left.
  tag="${tag}6"
  env -u GITHUB_ACTIONS PATH="$P" RETRY_ATTEMPT_TIMEOUT=600 \
    "$TMP/prefork/retry.sh" -- bash -c "sleep 30.$tag & sleep 20.$tag" 2>"$TMP/err" &
  rpid=$!
  /bin/sleep 1
  t0=$(date +%s); kill -TERM "$rpid"; bwait "$rpid" 12; rc=$brc; el=$(( $(date +%s) - t0 ))
  real_check "sigterm-before-fork rc=$rc in ${el}s (want 143, < 8 s)" test "$rc" = 143 -a "$el" -lt 8
  /bin/sleep 0.5
  real_check "sigterm-before-fork-no-orphan ($(alive "$tag") left)" test "$(alive "$tag")" = 0
  reap "$tag"
}
for d in "${impls[@]}"; do real_suite "$d"; done

# now_ms parses EPOCHREALTIME whatever the locale's decimal separator: `.`, `,` and
# ps_AF's U+066B (no such locale on most boxes, so the function itself is run on
# the three spellings: an unset EPOCHREALTIME loses its special meaning, and a
# plain variable of that name stands in for it). A separator now_ms does not drop
# is a syntax error in its $(( )), which retry.sh would report as a failed attempt.
nowms_src="$(sed -n '/^now_ms() {$/,/^}$/p' "$SCRIPT")"
if [ -z "$nowms_src" ]; then
  failn=$((failn + 1)); echo "FAIL now_ms-extract: no now_ms() { ... } block in $SCRIPT"
else
  for sep in . ',' $'\u066b'; do
    got="$(bash -c "$nowms_src"'
      unset EPOCHREALTIME; EPOCHREALTIME="1700000000${1}123456"; now_ms; echo "$NOW_MS"' _ "$sep" 2>&1 || true)"
    if [ "$got" = 1700000000123 ]; then
      pass=$((pass + 1)); printf 'ok   %-30s NOW_MS=%s\n' "now_ms-separator-[$sep]" "$got"
    else
      failn=$((failn + 1)); printf 'FAIL %-30s got [%s], want 1700000000123\n' "now_ms-separator-[$sep]" "$got"
    fi
  done
fi
echo "retry-test: timeout(1) implementations exercised: ${#impls[@]}"
[ "${#impls[@]}" -ge 2 ] || grep -q 'GNU coreutils' <<<"$(timeout --version 2>/dev/null | head -1)" \
  || echo "retry-test: NOTE: no GNU timeout on this box (gnutimeout absent): only $(timeout --version 2>/dev/null | head -1) was exercised"

echo "retry-test: $pass passed, $failn failed"
[ "$failn" -eq 0 ] && [ "$pass" -gt 0 ]
