#!/usr/bin/env bash
# Run one network command with bounded, visible retries:
#   scripts/retry.sh [--permanent ERE] [--expect ERE] [--stdout FILE] [--name LABEL]
#                    [--title TITLE] -- CMD [ARGS...]
#
# The one retry loop for every network step of the CI publish path and the host
# scripts (image pushes and pulls, registry reads, cosign signing, the SBOM read-back,
# the Trivy DB download). Wrappers: scripts/docker-pull-retry.sh,
# scripts/docker-push-retry.sh, scripts/publish-image.sh, scripts/install-tool.sh.
# scripts/check-net-retry.sh fails a workflow step that declares
# `# net: retry-helper` without calling one.
#
# POLARITY: a DENYLIST. Every failure is retried EXCEPT one whose output matches the
# permanent ERE (an auth refusal, a missing tag), which stops at once. That suits a
# registry or a download: the transient failures (a reset, an EOF, a TLS timeout, a
# 5xx, a 429, a hang) are many and open-ended, the permanent ones are few and named.
# base/build/apt-retry.sh is deliberately the opposite, an ALLOWLIST (retry only a
# named mirror-sync error), because inside an image build most apt failures are
# deterministic (a missing package, a bad pin) and a retry there costs minutes. Two
# helpers, one per execution context (CI/host vs. a Dockerfile RUN, POSIX sh); not
# a duplicate.
#
# Why this is not the "don't wrap it in a retry loop" anti-pattern of the
# ci-workflow skill (a QEMU compute hang retried blindly): a permanent error stops on
# the first attempt; every attempt is printed and bounded by RETRY_ATTEMPT_TIMEOUT;
# every retry is a ::warning annotation, so a green-after-retry run is visible in
# the run summary; exhaustion ends red with each attempt's last error.
#
# Tunables (environment; wrappers map their own DOCKER_* names onto these):
#   RETRY_ATTEMPTS         attempts in all, 1-999                          (default 3)
#   RETRY_WAITS            seconds before attempt 2, 3, ...; the last value repeats;
#                          empty = 0                                   (default "10 30")
#   RETRY_ATTEMPT_TIMEOUT  seconds per attempt, 0 = no limit; an attempt over it is
#                          sent TERM, then KILL RETRY_KILL_GRACE s later (timeout
#                          --kill-after), and counts as a transient failure (default 600)
#     600: the slowest network step wrapped in this repo measured 17.6 s (a full base
#     push, CI job 153984741164); every caller sets its own tighter value, so the
#     default only bounds a caller that forgot to: a hang costs 10 min, not the job.
#   RETRY_KILL_GRACE       seconds between the TERM and the KILL of a timed-out
#                          attempt, 1-999                               (default 30)
#   Budget of one call, every attempt timing out (the form every workflow comment
#   uses): RETRY_ATTEMPTS x (RETRY_ATTEMPT_TIMEOUT + RETRY_KILL_GRACE) + sum of waits.
# Options:
#   --permanent ERE  case-insensitive ERE matched against THAT attempt's stderr: a
#                    match stops at once (exit 3). Exit 126/127 (not executable / not
#                    found) is permanent too.
#   --expect ERE     case-insensitive ERE for a failure that is an ANSWER, not an
#                    error (a registry's "not found" when asking whether a tag
#                    exists): a match (checked after --permanent) stops at once with
#                    exit 4 and no error annotation; the caller decides what it means.
#   --stdout FILE    the command's stdout goes to FILE, truncated before every attempt,
#                    so FILE holds the last attempt's output only. Without it the
#                    command's stdout goes to stderr: this helper writes NOTHING to
#                    stdout, so `x="$(scripts/retry.sh ...)"` is always empty.
#   --name LABEL     the label in messages (default: CMD).
#   --title TITLE    the title of the ::warning / ::error annotations (default
#                    "retry"; [A-Za-z0-9._-]+). The CI self-test uses its own title
#                    (retry-selftest), so its planted failure is never read as a real
#                    retry.
# The command sees RETRY_ATTEMPT (this attempt's number) and RETRY_ATTEMPTS.
# Its stderr is shown live and kept in a per-attempt temp log (removed on exit).
#
# Signals. Every attempt runs under timeout(1), also when RETRY_ATTEMPT_TIMEOUT is 0
# (then `timeout 0`: no limit). timeout makes itself a process-group leader
# (measured on GNU coreutils and on uutils coreutils 0.10.0, Ubuntu 26.04's default
# `timeout`, a duration of 0 included), so the attempt, its children and
# grandchildren are one group. Neither implementation reliably cleans that group
# up: on expiry both TERM the group, and when the direct child exits on that TERM
# they return without sending any KILL, so a grandchild that ignores TERM
# survives, keeps tee's pipe open, and the attempt hangs past its timeout. Measured
# on this repo's dev box with uutils coreutils 0.10.0 AND GNU coreutils 9.7:
# `timeout -k 2 1 bash -c 'sh -c "trap \"\" TERM; sleep 15" & sleep 15' | cat` held
# the pipe 15 s under both (scripts/retry-test.sh repeats that shape under every
# implementation it finds). When --kill-after does fire (the direct child ignores
# TERM too), GNU KILLs the whole group and uutils 0.10.0 only its direct child.
# So timeout(1) is not trusted to clean up, whichever implementation runs:
# a small bash wrapper starts it in the background, writes its pid (= the group id)
# to a pid file, waits for it, and then KILLs whatever is left of that group,
# whichever implementation ran. Nothing the command started survives its attempt
# (a daemon it forks is killed too). The attempt runs in the background and is
# waited for, so a SIGINT (Ctrl-C reaches this script's group, not the attempt's)
# or a SIGTERM to this script is handled at once: TERM goes to the attempt's whole
# group (or to the sleep between attempts), this script waits for the wrapper,
# whose sweep KILLs what is left, then exits 130 (INT) or 143 (TERM). A signal that
# lands before the wrapper has written the pid file: the handler polls it for 1 s,
# then TERMs the wrapper itself, which forwards TERM to the group once it knows it:
# a TERM that reaches the wrapper before it has forked timeout(1), or before it
# has recorded its pid, is remembered and forwarded right after the fork.
#
# A failed attempt is reported as "attempt timed out after Ns" only when it exited
# 124 or 137 AND ran for at least RETRY_ATTEMPT_TIMEOUT seconds, measured in
# milliseconds from bash's EPOCHREALTIME (bash >= 5.0); a command that exits 124
# itself, or is KILLed early, is reported with its own exit status and last line.
# Without EPOCHREALTIME (bash 4) it falls back to SECONDS, which counts whole-second
# ticks: an own 124 less than a second before the limit can then read as a timeout.
#
# STDIN. The command reads this script's stdin (a background job would otherwise get
# /dev/null), and attempt 1 consumes it: a retried attempt reads EOF. A command
# that needs input must produce it itself (a file argument, a here-string inside a
# `bash -c`); never pipe into this helper. scripts/check-net-retry.sh refuses a
# pipe into a helper in a workflow step.
#
# Messages (stderr): "<name>: attempt i/N", "<name>: attempt i/N failed (exit rc): <last
# error line>", "<name>: retrying in Ws", on success "<name>: succeeded (attempt i/N)
# attempts=i", on exhaustion "ERROR: <name>: failed after N attempt(s)" plus one line
# per attempt. With GITHUB_ACTIONS=true each retried failure is also a
# `::warning title=<TITLE>::` line and the final failure an `::error title=<TITLE>::`
# line (the runner reads workflow commands from stderr as well as stdout).
# Exit: 0 success; 1 every attempt failed; 2 usage or a bad tunable; 3 permanent error;
# 4 an --expect answer; 130 / 143 interrupted by SIGINT / SIGTERM.
set -euo pipefail

me=retry
usage() {
  echo "usage: $0 [--permanent ERE] [--expect ERE] [--stdout FILE] [--name LABEL] [--title TITLE] -- CMD [ARGS...]" >&2
  exit 2
}

permanent="" expect="" out_file="" name="" title=retry
while [ "$#" -gt 0 ]; do
  case "$1" in
    --permanent) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; permanent="$2"; shift 2 ;;
    --expect) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; expect="$2"; shift 2 ;;
    --stdout) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; out_file="$2"; shift 2 ;;
    --name) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; name="$2"; shift 2 ;;
    --title) [ "$#" -ge 2 ] && [[ $2 =~ ^[A-Za-z0-9._-]+$ ]] || usage; title="$2"; shift 2 ;;
    --) shift; break ;;
    *) usage ;;
  esac
done
[ "$#" -gt 0 ] && [ -n "$1" ] || usage
name="${name:-$1}"

attempts="${RETRY_ATTEMPTS:-3}"
waits="${RETRY_WAITS-10 30}"
tmo="${RETRY_ATTEMPT_TIMEOUT:-600}"
grace="${RETRY_KILL_GRACE:-30}"
[[ $attempts =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: RETRY_ATTEMPTS must be 1-999, got '$attempts'" >&2; exit 2; }
[[ $tmo =~ ^(0|[1-9][0-9]{0,4})$ ]] || { echo "$me: RETRY_ATTEMPT_TIMEOUT must be whole seconds (0-99999, 0 = none), got '$tmo'" >&2; exit 2; }
[[ $grace =~ ^[1-9][0-9]{0,2}$ ]] || { echo "$me: RETRY_KILL_GRACE must be 1-999 seconds, got '$grace'" >&2; exit 2; }
read -r -a wait_list <<<"$waits" || true
[ "${#wait_list[@]}" -gt 0 ] || wait_list=(0)
for w in "${wait_list[@]}"; do
  [[ $w =~ ^[0-9]{1,4}$ ]] || { echo "$me: RETRY_WAITS must be whole seconds (0-9999), got '$waits'" >&2; exit 2; }
done
# grep exits 2 on a malformed ERE: refuse it here, not after the first failure.
for opt in permanent expect; do
  ere="${!opt}"
  [ -n "$ere" ] || continue
  prc=0; grep -qiE -- "$ere" </dev/null 2>/dev/null || prc=$?
  [ "$prc" -ne 2 ] || { echo "$me: --$opt is not a valid ERE: '$ere'" >&2; exit 2; }
done
if [ -n "$out_file" ]; then
  : >"$out_file" || { echo "$me: cannot write --stdout file '$out_file'" >&2; exit 2; }
fi

log="$(mktemp)"
pidf="$(mktemp)"
trap 'rm -f "$log" "$pidf"' EXIT
exec 4<&0

gha() { [ "${GITHUB_ACTIONS:-}" = true ]; }
# now_ms: set NOW_MS to the wall clock in milliseconds (EPOCHREALTIME, bash >= 5.0;
# its separator follows the locale: `.`, `,`, `٫` or any other, so every non-digit is
# dropped; the fraction always has 6 digits), else SECONDS x 1000. No subshell.
now_ms() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    local t="${EPOCHREALTIME//[!0-9]/}"
    NOW_MS=$((10#$t / 1000))
  else
    NOW_MS=$((SECONDS * 1000))
  fi
}
# A workflow-command message must not carry a raw %, CR or LF.
esc() { local s="${1//%/%25}"; s="${s//$'\r'/%0D}"; printf '%s' "${s//$'\n'/%0A}"; }

bpid="" spid="" i=0
# on_signal SIG CODE: stop the running attempt's whole group (timeout(1) leads it,
# its pid is in $pidf) or the sleep between attempts, wait for it, exit CODE.
# shellcheck disable=SC2329 # invoked by the INT/TERM traps below
on_signal() {
  local tpid=""
  trap '' INT TERM
  echo "$name: interrupted by SIG$1 during attempt $i/$attempts: stopping it" >&2
  if [ -n "$spid" ]; then kill -TERM "$spid" 2>/dev/null || true; fi
  if [ -n "$bpid" ]; then
    # The wrapper writes the pid file right after it forks timeout(1); a signal can
    # land before that. Poll for up to 1 s, then TERM the wrapper (and tee), whose
    # trap forwards TERM to the group as soon as it knows it.
    local _k
    for _k in 1 2 3 4 5 6 7 8 9 10; do
      tpid="$(cat "$pidf" 2>/dev/null || true)"
      if [[ $tpid =~ ^[0-9]+$ ]]; then break; fi
      sleep 0.1
    done
    if [[ $tpid =~ ^[0-9]+$ ]]; then
      kill -TERM -- "-$tpid" 2>/dev/null || kill -TERM "$tpid" 2>/dev/null || true
    else
      pkill -TERM -P "$bpid" 2>/dev/null || true
    fi
    wait "$bpid" 2>/dev/null || true
  fi
  exit "$2"
}
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM

# attempt CMD...: one attempt. stdout -> fd 3 (FILE or stderr); stderr -> tee (live
# on stderr + this attempt's log). The wrapper bash starts timeout(1) in the
# background (stdin passed on explicitly), writes timeout's pid (its process-group
# id) to the pid file for on_signal, waits for it, then KILLs what is left of that
# group (uutils timeout leaves grandchildren behind), so tee sees EOF and the log is
# complete when read. A TERM to the wrapper (on_signal's fallback) is forwarded to
# the group; a TERM that arrives before `t` is set is remembered (sig) and
# forwarded right after the fork. `wait` runs with stderr discarded: bash's own
# "Killed" job notice would otherwise become the last line of the attempt's log,
# hiding the command's real last error. Exits with timeout's status.
# shellcheck disable=SC2016 # the wrapper's $t/$0/$@ expand in the child bash
WRAPPER='t="" sig=""
trap '"'"'sig=1; if [ -n "$t" ]; then kill -TERM -- "-$t" 2>/dev/null || kill -TERM "$t" 2>/dev/null; fi'"'"' TERM
"$@" <&0 &
t=$!
printf "%s" "$t" >"$0"
if [ -n "$sig" ]; then kill -TERM -- "-$t" 2>/dev/null || kill -TERM "$t" 2>/dev/null; fi
rc=0
while :; do
  if wait "$t" 2>/dev/null; then rc=0; else rc=$?; fi
  kill -0 "$t" 2>/dev/null || break
done
kill -KILL -- "-$t" 2>/dev/null
exit "$rc"'
attempt() {
  bash -c "$WRAPPER" "$pidf" timeout --kill-after="$grace" "$tmo" "$@" \
    2>&1 1>&3 3>&- | tee "$log" >&2
  return "${PIPESTATUS[0]}"
}
export RETRY_ATTEMPTS="$attempts"
summary=() rc=0
while :; do
  i=$((i + 1))
  echo "$name: attempt $i/$attempts" >&2
  export RETRY_ATTEMPT="$i"
  now_ms; t_start=$NOW_MS
  : >"$pidf"
  # Never `3>/dev/stderr`: when stderr is a file, that reopens it truncated.
  if [ -n "$out_file" ]; then attempt "$@" 3>"$out_file" <&4 &
  else attempt "$@" 3>&2 <&4 &
  fi
  bpid=$!
  rc=0
  wait "$bpid" || rc=$?
  bpid=""
  if [ "$rc" -eq 0 ]; then
    echo "$name: succeeded (attempt $i/$attempts) attempts=$i" >&2
    exit 0
  fi
  last="$(awk 'NF { l = $0 } END { print l }' "$log")"
  # 124/137 is a timeout only when the attempt really ran its full limit.
  now_ms
  if [ "$tmo" -gt 0 ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && [ $((NOW_MS - t_start)) -ge $((tmo * 1000)) ]; then
    last="attempt timed out after ${tmo}s${last:+ (last output: $last)}"
  fi
  if [ -n "$expect" ] && ! { [ -n "$permanent" ] && grep -qiE -- "$permanent" "$log"; } \
     && grep -qiE -- "$expect" "$log"; then
    echo "$name: attempt $i/$attempts answered (exit $rc): $last (expected answer, no retry)" >&2
    exit 4
  fi
  echo "$name: attempt $i/$attempts failed (exit $rc): $last" >&2
  summary+=("attempt $i/$attempts: exit $rc: $last")
  if [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ] \
     || { [ -n "$permanent" ] && grep -qiE -- "$permanent" "$log"; }; then
    echo "ERROR: $name: failed with a permanent error (no retry), attempt $i/$attempts: $last" >&2
    if gha; then printf '::error title=%s::%s\n' "$title" "$(esc "$name: permanent error (no retry): $last")" >&2; fi
    exit 3
  fi
  [ "$i" -lt "$attempts" ] || break
  idx=$((i - 1))
  [ "$idx" -lt "${#wait_list[@]}" ] || idx=$((${#wait_list[@]} - 1))
  if gha; then
    printf '::warning title=%s::%s\n' "$title" "$(esc "$name attempt $i/$attempts: $last")" >&2
  fi
  echo "$name: retrying in ${wait_list[$idx]}s" >&2
  sleep "${wait_list[$idx]}" &
  spid=$!
  wait "$spid" || true
  spid=""
done
echo "ERROR: $name: failed after $attempts attempt(s). Last error per attempt:" >&2
printf '  %s\n' "${summary[@]}" >&2
if gha; then printf '::error title=%s::%s\n' "$title" "$(esc "$name: failed after $attempts attempt(s): $last")" >&2; fi
exit 1
