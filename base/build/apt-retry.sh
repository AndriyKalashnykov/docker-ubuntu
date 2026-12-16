# shellcheck shell=sh
# apt-retry: SOURCED (never executed; installed mode 0644) by every Dockerfile RUN
# that runs `apt-get update` or the get.docker.com script. It retries the whole
# step while an Ubuntu mirror is mid-publish (a by-hash 404 followed by a stale
# by-path index: "File has unexpected size ... Mirror sync in progress?", a
# "Hash Sum mismatch", or a .deb 404), which apt's own Acquire::Retries and
# Acquire::By-Hash=force do not recover from (measured). Any other failure stops
# at once. The loop is written out in each RUN, so hadolint still sees apt-get:
#
#   RUN . /usr/local/lib/docker-ubuntu/apt-retry.sh \
#       && until { apt-get update && apt-get install -y --no-install-recommends PKG; } >"$APT_RETRY_LOG" 2>&1; \
#          do apt_retry_wait "$?"; done \
#       && apt_retry_done
#
# The step's output goes to $APT_RETRY_LOG (a file, not `| tee`: a SHELL without
# pipefail would lose apt's exit status) and is printed after every attempt.
# Constants for the image build (no build ARG or ENV sets them, on purpose; only
# scripts/apt-retry-test.sh overrides them, through the environment), read when a
# retry is decided:
#   APT_RETRY_ATTEMPTS   total attempts           (default 4)
#   APT_RETRY_BASE_DELAY first wait in seconds; doubles per retry (default 30:
#                        30, 60, 120 = 210 s of waiting at most per RUN)
# Exit status: the last attempt's own (apt's 100, curl's, sh's), on the
# no-transient-error stop and when every attempt failed; 2 on a bad setting.
# POSIX sh: a RUN may run under /bin/sh, bash, or bash -o pipefail.

APT_RETRY_N=0
APT_RETRY_LOG="$(mktemp /tmp/apt-retry.XXXXXX)" || {
  echo "apt-retry: cannot create a log file under /tmp" >&2
  exit 1
}

# apt_retry_wait RC: called in the until-loop body with the failed attempt's status.
# Prints the attempt's output, then retries (after a sleep), or exits the RUN.
apt_retry_wait() {
  _ar_rc=$1
  [ "$_ar_rc" -ne 0 ] 2>/dev/null || _ar_rc=1
  APT_RETRY_N=$((APT_RETRY_N + 1))
  _ar_max=${APT_RETRY_ATTEMPTS:-4}
  _ar_base=${APT_RETRY_BASE_DELAY:-30}
  cat "$APT_RETRY_LOG"
  case "$_ar_max" in '' | *[!0-9]* | 0)
    echo "apt-retry: APT_RETRY_ATTEMPTS must be a positive integer, got '$_ar_max'" >&2
    rm -f "$APT_RETRY_LOG"
    exit 2 ;;
  esac
  case "$_ar_base" in '' | *[!0-9]*)
    echo "apt-retry: APT_RETRY_BASE_DELAY must be a non-negative integer, got '$_ar_base'" >&2
    rm -f "$APT_RETRY_LOG"
    exit 2 ;;
  esac
  if ! grep -qE 'Failed to fetch|Hash Sum mismatch|Mirror sync in progress|unexpected size' "$APT_RETRY_LOG"; then
    printf 'apt-retry: attempt %s failed (exit %s) with no transient mirror error in its output; not retrying\n' \
      "$APT_RETRY_N" "$_ar_rc" >&2
    rm -f "$APT_RETRY_LOG"
    exit "$_ar_rc"
  fi
  if [ "$APT_RETRY_N" -ge "$_ar_max" ]; then
    printf 'apt-retry: apt-get failed on all %s attempts; if the errors above say "Mirror sync in progress?", "Hash Sum mismatch" or "404  Not Found", the Ubuntu archive is mid-publish: re-run later. Any other error is not transient.\n' \
      "$_ar_max" >&2
    rm -f "$APT_RETRY_LOG"
    exit "$_ar_rc"
  fi
  _ar_d=$((_ar_base * (1 << (APT_RETRY_N - 1))))
  printf 'apt-retry: attempt %s/%s failed; retrying in %ss\n' "$APT_RETRY_N" "$_ar_max" "$_ar_d" >&2
  sleep "$_ar_d"
}

# apt_retry_done: after the loop succeeded, print the successful attempt's output.
apt_retry_done() {
  cat "$APT_RETRY_LOG"
  rm -f "$APT_RETRY_LOG"
}
