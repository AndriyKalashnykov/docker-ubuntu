#!/usr/bin/env bash
# Every Dockerfile RUN that runs apt (apt-get/apt/aptitude update|install|reinstall|
# upgrade|dist-upgrade|full-upgrade|safe-upgrade|dselect-upgrade|build-dep|source,
# option words and values before the verb, an absolute path, sudo forms included:
# hadolint does not see apt-get behind sudo; inside a quoted `bash -c '…'` too, and
# with the verb ended by any non-word character: `update>/dev/null`, `update&&…`),
# add-apt-repository (it runs apt update) or the get.docker.com script (any case)
# must go through base/build/apt-retry.sh:
#   RUN . /usr/local/lib/docker-ubuntu/apt-retry.sh \
#       && until { <apt or get.docker.com step>; } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done \
#       && apt_retry_done ...
# Checked per RUN (comment lines dropped, `\` continuations joined, as Docker does):
#   - the helper is sourced (`.`/`source`) before the loop;
#   - exactly one `until { … } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done`;
#   - the loop body contains the apt/get.docker.com step, and NOTHING outside the
#     loop runs one (a second, unwrapped apt-get install fails);
#   - apt_retry_done follows the loop;
#   - every `apt-get install`/`apt install` has --no-install-recommends (hadolint's
#     DL3015 does not fire behind sudo);
#   - a RUN that runs an apt update (apt/apt-get/aptitude update, add-apt-repository,
#     get.docker.com) runs `rm -rf /var/lib/apt/lists/*` after the loop (DL3009);
#   - a RUN with a pipe (`|`, not `||`) runs under a SHELL instruction of the same
#     stage that sets `-o pipefail` (a FROM resets it: an inherited SHELL is not
#     visible here, so it counts as no pipefail);
#   - an exec-form RUN (`RUN ["apt-get", …]`) that runs any of these fails: it has
#     no shell, so it cannot be wrapped.
# A Dockerfile whose FROM does not use ${BASE_IMAGE} (base itself) must also COPY
# the helper to /usr/local/lib/docker-ubuntu/apt-retry.sh before its first such RUN,
# from a source that exists in its build context.
# NOT seen (stated, not solved): apt reached through a script file
# (`RUN ./install.sh`, a COPY'd installer), a variable or command substitution
# holding the command (`RUN $APT update`, `RUN "$(echo apt-get)" update`), an
# alias or a function, a word split by quotes (`apt-g'et' update`) or by a
# continuation inside the word, or apt run by another program (a Makefile, a
# package's maintainer script). A RUN heredoc and a `# escape=` directive are
# REFUSED (exit 2) rather than parsed.
# Usage: scripts/check-apt-retry.sh [DOCKERFILE...]
#   default: every tracked or untracked-not-ignored *Dockerfile (git ls-files).
# Exit: 0 pass, 1 a RUN is unprotected or nothing was checked, 2 usage/parse error.
set -euo pipefail

HELPER_DEST=/usr/local/lib/docker-ubuntu/apt-retry.sh

if [ "$#" -gt 0 ]; then
  files=("$@")
else
  cd "$(dirname "$0")/.."
  files=()
  while IFS= read -r f; do
    if [ -n "$f" ]; then files+=("$f"); fi
  done < <(git ls-files --cached --others --exclude-standard -- '*Dockerfile')
fi
[ "${#files[@]}" -gt 0 ] || { echo "check-apt-retry: FAIL: no Dockerfiles to check" >&2; exit 1; }

# ERE fragments (used unquoted on the right of =~, so they stay regexes).
# An apt command word: not preceded by a word char, `.` or `-` (so `add-apt-…` and
# `foo.apt` are not), `/` allowed (`/usr/bin/apt-get`); then any option words and
# option VALUES (`-o Dpkg::Options::=--force-confold`), none containing ; & | ( ) { },
# then the verb, ended by any character that cannot continue a command word (a quote,
# a redirection, an operator, a space) or the end of the text.
APTW='(^|[^A-Za-z0-9_.-])(apt|apt-get|aptitude)([[:space:]]+[^[:space:];&|(){}]+)*[[:space:]]+'
APTEND='([^A-Za-z0-9_-]|$)'
APT="${APTW}(update|install|reinstall|upgrade|dist-upgrade|full-upgrade|safe-upgrade|dselect-upgrade|build-dep|source)${APTEND}"
APTUPD="${APTW}update${APTEND}"
ADDAPT="(^|[^A-Za-z0-9_.-])add-apt-repository${APTEND}"
# matched against the LOWERCASED text (is_gd): a URL host is case-insensitive.
DOCKERSH='get\.docker\.com'
# apt-get/apt install (DL3015's scope), checked per command segment.
APTINST='(^|[^A-Za-z0-9_.-])(apt|apt-get)([[:space:]]+[^[:space:];&|(){}]+)*[[:space:]]+install([^A-Za-z0-9_-]|$)'
RMLISTS='(^|[;&|[:space:]])rm[[:space:]]+(-[A-Za-z]+[[:space:]]+)*[^;&|]*/var/lib/apt/lists/\*'
PIPE='(^|[^|])\|([^|]|$)'
PIPEFAIL='"-[A-Za-z]*o"[[:space:]]*,[[:space:]]*"pipefail"'
SRC='(^|[;&|[:space:]])(\.|source)[[:space:]]+/usr/local/lib/docker-ubuntu/apt-retry\.sh([[:space:];&|]|$)'
# shellcheck disable=SC2016  # $APT_RETRY_LOG / "$?" are literal Dockerfile text
LOOP='until[[:space:]]+\{(.*)\}[[:space:]]*>[[:space:]]*"\$APT_RETRY_LOG"[[:space:]]+2>&1[[:space:]]*;[[:space:]]*do[[:space:]]+apt_retry_wait[[:space:]]+"\$\?"[[:space:]]*;[[:space:]]*done'
HEREDOC='<<-?[[:space:]]*["'\'']?[A-Za-z_]'

# logical FILE: one Dockerfile instruction per line, "LINE<TAB>TEXT" (comment lines
# dropped, continuations joined with a space, CR stripped).
logical() {
  awk '
    { sub(/\r$/, "") }
    /^[[:space:]]*#/ { next }
    {
      if (!cont) { if ($0 ~ /^[[:space:]]*$/) next; start = NR; buf = "" }
      line = $0
      if (line ~ /\\[[:space:]]*$/) { sub(/\\[[:space:]]*$/, "", line); buf = buf line " "; cont = 1; next }
      buf = buf line; cont = 0; print start "\t" buf
    }
    END { if (cont) print start "\t" buf }
  ' "$1"
}

nfiles=0 nrun=0 nchecked=0 nbad=0
report() { echo "  $1"; nbad=$((nbad + 1)); }
# is_apt TEXT: TEXT runs apt, add-apt-repository or get.docker.com.
is_apt() { [[ $1 =~ $APT || $1 =~ $ADDAPT ]] || is_gd "$1"; }
# is_gd TEXT: TEXT names get.docker.com, in any case.
is_gd() { local l="${1,,}"; [[ $l =~ $DOCKERSH ]]; }
# segments TEXT: one shell command per line (split on && || ; | { } ( ) and newlines).
segments() {
  local t=$1
  t="${t//&&/$'\n'}"; t="${t//||/$'\n'}"
  t="${t//[;|\{\}()]/$'\n'}"
  printf '%s\n' "$t"
}

for f in "${files[@]}"; do
  [ -f "$f" ] && [ -r "$f" ] || { echo "check-apt-retry: ERROR: cannot read $f" >&2; exit 2; }
  if grep -qiE '^#[[:space:]]*escape[[:space:]]*=' "$f"; then
    echo "check-apt-retry: ERROR: $f sets an escape directive; this gate parses only the default \\ continuation" >&2
    exit 2
  fi
  nfiles=$((nfiles + 1))
  ctx="$(dirname "$f")"
  variant=0 copied=0 pipefail=0
  while IFS=$'\t' read -r ln text; do
    [ -n "$ln" ] || continue
    kw="${text#"${text%%[![:space:]]*}"}"
    kw="${kw%%[[:space:]]*}"
    kw="$(printf '%s' "$kw" | tr '[:lower:]' '[:upper:]')"
    case "$kw" in
      FROM)
        pipefail=0
        if [[ $text =~ BASE_IMAGE ]]; then variant=1; fi ;;
      SHELL)
        pipefail=0
        if [[ $text =~ $PIPEFAIL ]]; then pipefail=1; fi ;;
      COPY)
        if [[ $text =~ [[:space:]]([^[:space:]]+)[[:space:]]+"$HELPER_DEST"[[:space:]]*$ ]]; then
          if [ -f "$ctx/${BASH_REMATCH[1]}" ]; then
            copied=1
          else
            report "$f:$ln: COPY source ${BASH_REMATCH[1]} of the apt-retry helper does not exist in $ctx"
          fi
        fi ;;
      RUN)
        nrun=$((nrun + 1))
        if [[ $text =~ $HEREDOC ]]; then
          echo "check-apt-retry: ERROR: $f:$ln: RUN heredoc; this gate does not parse heredocs" >&2
          exit 2
        fi
        # exec form: drop RUN and its --flags; a leading [ is a JSON array.
        args="${text#"${text%%[![:space:]]*}"}"; args="${args#*[[:space:]]}"
        while [[ $args =~ ^[[:space:]]*--[^[:space:]]+[[:space:]]+(.*)$ ]]; do args="${BASH_REMATCH[1]}"; done
        args="${args#"${args%%[![:space:]]*}"}"
        if [ "${args:0:1}" = "[" ]; then
          ex="${args//[\[\]\",]/ }"
          if is_apt "$ex"; then
            nchecked=$((nchecked + 1))
            report "$f:$ln: exec-form RUN runs apt/get.docker.com; it has no shell, so it cannot be wrapped in the apt-retry loop (use the shell form)"
          fi
          continue
        fi
        if ! is_apt "$text"; then continue; fi
        nchecked=$((nchecked + 1))
        if [[ $text =~ $PIPE ]] && [ "$pipefail" = 0 ]; then
          report "$f:$ln: apt/get.docker.com RUN with a pipe, but no SHELL [\"…\", \"-o\", \"pipefail\", …] earlier in this stage (a failed left side would be lost)"
        fi
        while IFS= read -r seg; do
          if [[ $seg =~ $APTINST ]] && ! [[ $seg =~ (^|[[:space:]])--no-install-recommends([^A-Za-z0-9_-]|$) ]]; then
            report "$f:$ln: apt install without --no-install-recommends (DL3015; hadolint does not see it behind sudo)"
          fi
        done < <(segments "$text")
        if [ "$variant" = 0 ] && [ "$copied" = 0 ]; then
          report "$f:$ln: apt RUN before any COPY of the helper to $HELPER_DEST"
        fi
        nwait="$(grep -o 'apt_retry_wait' <<<"$text" | grep -c . || true)"
        if [ "$nwait" != 1 ] || ! [[ $text =~ $LOOP ]]; then
          report "$f:$ln: apt/get.docker.com RUN without exactly one apt-retry loop (until { …; } >\"\$APT_RETRY_LOG\" 2>&1; do apt_retry_wait \"\$?\"; done)"
          continue
        fi
        m="${BASH_REMATCH[0]}" body="${BASH_REMATCH[1]}"
        before="${text%%"$m"*}" after="${text#*"$m"}"
        if ! [[ $before =~ $SRC ]]; then
          report "$f:$ln: the loop runs before the helper is sourced (. $HELPER_DEST)"
        fi
        if ! is_apt "$body"; then
          report "$f:$ln: the apt-retry loop does not contain the apt/get.docker.com step"
        fi
        if is_apt "$before" || is_apt "$after"; then
          report "$f:$ln: an apt/get.docker.com step runs OUTSIDE the apt-retry loop"
        fi
        if ! [[ $after =~ (^|[;&|[:space:]])apt_retry_done([[:space:];&|]|$) ]]; then
          report "$f:$ln: no apt_retry_done after the loop (the successful attempt's output is never printed)"
        fi
        if { [[ $body =~ $APTUPD || $body =~ $ADDAPT ]] || is_gd "$body"; } && ! [[ $after =~ $RMLISTS ]]; then
          report "$f:$ln: the RUN updates the apt lists but does not rm -rf /var/lib/apt/lists/* after the loop (DL3009)"
        fi ;;
    esac
  done < <(logical "$f")
done

if [ "$nbad" -gt 0 ]; then
  echo "check-apt-retry: FAIL: $nbad problem(s) above (checked $nchecked apt RUN(s) of $nrun RUN(s) in $nfiles Dockerfile(s))"
  exit 1
fi
if [ "$nchecked" -eq 0 ]; then
  echo "check-apt-retry: FAIL: checked 0 apt RUN(s) of $nrun RUN(s) in $nfiles Dockerfile(s): nothing to check (fail closed)"
  exit 1
fi
echo "check-apt-retry: PASS: checked $nchecked apt RUN(s) of $nrun RUN(s) in $nfiles Dockerfile(s), all inside the apt-retry loop"
