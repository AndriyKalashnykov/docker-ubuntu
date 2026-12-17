#!/usr/bin/env bash
# SC2016: the single-quoted $APT_RETRY_LOG / "$?" are literal Dockerfile text, on purpose.
# shellcheck disable=SC2016
# Offline RED/GREEN proof of scripts/check-apt-retry.sh: fixture Dockerfiles (written
# into a mktemp dir) that the gate must pass (rc 0) or fail (rc 1, with the named
# reason) or refuse (rc 2), plus the real tree (rc 0) and the real tree with each
# protected RUN reverted to its unwrapped form (rc 1). Each case prints ok/WRONG;
# any WRONG, or zero cases, exits 1.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
CHECK="$ROOT/scripts/check-apt-retry.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

n=0 wrong=0
# expect NAME RC PATTERN FILE...: run the gate on FILEs; rc must equal RC and, when
# PATTERN is non-empty, the combined output must contain it (fixed string).
expect() {
  local name=$1 want=$2 pat=$3 out rc
  shift 3
  n=$((n + 1))
  rc=0; out="$("$CHECK" "$@" 2>&1)" || rc=$?
  if [ "$rc" = "$want" ] && { [ -z "$pat" ] || grep -qF -- "$pat" <<<"$out"; }; then
    echo "ok    $name (rc $rc)"
  else
    echo "WRONG $name: want rc $want${pat:+ and \"$pat\"}, got rc $rc:"
    printf '%s\n' "$out" | sed 's/^/      /'
    wrong=$((wrong + 1))
  fi
}

# expect_all NAME RC FILE PATTERN...: like expect, on one FILE, and EVERY pattern must
# be in the output (one per form in a multi-RUN fixture, so each form is proven alone).
expect_all() {
  local name=$1 want=$2 file=$3 out rc p miss=""
  shift 3
  n=$((n + 1))
  rc=0; out="$("$CHECK" "$file" 2>&1)" || rc=$?
  for p in "$@"; do
    if ! grep -qF -- "$p" <<<"$out"; then miss="$miss
      missing: $p"; fi
  done
  if [ "$rc" = "$want" ] && [ -z "$miss" ] && [ "$#" -gt 0 ]; then
    echo "ok    $name (rc $rc, $# pattern(s))"
  else
    echo "WRONG $name: want rc $want, got rc $rc$miss"
    printf '%s\n' "$out" | sed 's/^/      /'
    wrong=$((wrong + 1))
  fi
}

# fx NAME CONTENT: write a fixture Dockerfile in its own context dir, with the helper.
fx() {
  mkdir -p "$TMP/$1/build"
  : > "$TMP/$1/build/apt-retry.sh"
  printf '%s\n' "$2" > "$TMP/$1/Dockerfile"
}

COPYH='COPY --chmod=0644 build/apt-retry.sh /usr/local/lib/docker-ubuntu/apt-retry.sh'
SRC='. /usr/local/lib/docker-ubuntu/apt-retry.sh'
LOOPEND='>"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done'

fx good "FROM ubuntu:26.04
$COPYH
RUN $SRC \\
    && until { apt-get update && apt-get install -y --no-install-recommends curl; } $LOOPEND \\
    && apt_retry_done \\
    && rm -rf /var/lib/apt/lists/*"
expect good 0 'checked 1 apt RUN(s) of 1 RUN(s)' "$TMP/good/Dockerfile"

fx variant-sudo 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN echo unrelated
RUN '"$SRC"' \
    && until { sudo apt-get update && sudo apt-get install -y --no-install-recommends libicu78; } \
       '"$LOOPEND"' \
    && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*'
expect variant-sudo-wrapped 0 'checked 1 apt RUN(s) of 2 RUN(s)' "$TMP/variant-sudo/Dockerfile"

PF='SHELL ["/bin/bash", "-o", "pipefail", "-c"]'
fx getdocker "FROM ubuntu:26.04
$COPYH
$PF
RUN $SRC \\
    && until { curl -fsSL https://get.docker.com/ | sudo sh; } $LOOPEND \\
    && apt_retry_done && rm -rf /var/lib/apt/lists/*"
expect getdocker-wrapped 0 'checked 1 apt RUN(s)' "$TMP/getdocker/Dockerfile"

fx plain "FROM ubuntu:26.04
$COPYH
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*"
expect plain-unwrapped 1 'without exactly one apt-retry loop' "$TMP/plain/Dockerfile"

fx sudo-plain 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN sudo apt-get update && sudo apt-get install -y --no-install-recommends libicu78'
expect sudo-unwrapped 1 'without exactly one apt-retry loop' "$TMP/sudo-plain/Dockerfile"

fx sudo-split 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN sudo apt-get \
    # a comment line inside the continuation (Docker drops it)
    update'
expect sudo-split-over-continuation 1 'without exactly one apt-retry loop' "$TMP/sudo-split/Dockerfile"

fx qq "FROM ubuntu:26.04
$COPYH
run apt-get -qq update"
expect lowercase-run-and-option-before-verb 1 'without exactly one apt-retry loop' "$TMP/qq/Dockerfile"

fx gd-plain "FROM ubuntu:26.04
$COPYH
RUN curl -fsSL https://get.docker.com/ | sudo sh"
expect getdocker-unwrapped 1 'without exactly one apt-retry loop' "$TMP/gd-plain/Dockerfile"

fx outside "FROM ubuntu:26.04
$COPYH
RUN $SRC \\
    && until { apt-get update && apt-get install -y --no-install-recommends curl; } $LOOPEND \\
    && apt_retry_done \\
    && apt-get install -y --no-install-recommends git"
expect second-install-outside-loop 1 'OUTSIDE the apt-retry loop' "$TMP/outside/Dockerfile"

fx nosrc "FROM ubuntu:26.04
$COPYH
RUN until { apt-get update; } $LOOPEND && apt_retry_done"
expect not-sourced 1 'before the helper is sourced' "$TMP/nosrc/Dockerfile"

fx nodone "FROM ubuntu:26.04
$COPYH
RUN $SRC && until { apt-get update; } $LOOPEND && rm -rf /var/lib/apt/lists/*"
expect no-apt-retry-done 1 'no apt_retry_done after the loop' "$TMP/nodone/Dockerfile"

fx emptyloop "FROM ubuntu:26.04
$COPYH
RUN $SRC && until { true; } $LOOPEND && apt_retry_done && apt-get update"
expect loop-without-apt 1 'does not contain the apt/get.docker.com step' "$TMP/emptyloop/Dockerfile"

fx nocopy "FROM ubuntu:26.04
RUN $SRC && until { apt-get update; } $LOOPEND && apt_retry_done"
expect base-without-copy 1 'before any COPY of the helper' "$TMP/nocopy/Dockerfile"

fx copylate "FROM ubuntu:26.04
RUN $SRC && until { apt-get update; } $LOOPEND && apt_retry_done
$COPYH"
expect copy-after-first-apt-run 1 'before any COPY of the helper' "$TMP/copylate/Dockerfile"

fx nosrcfile "FROM ubuntu:26.04
$COPYH
RUN $SRC && until { apt-get update; } $LOOPEND && apt_retry_done"
rm -f "$TMP/nosrcfile/build/apt-retry.sh"
expect copy-source-missing 1 'does not exist in' "$TMP/nosrcfile/Dockerfile"

fx twoloops "FROM ubuntu:26.04
$COPYH
RUN $SRC && until { apt-get update; } $LOOPEND && apt_retry_done && until { apt-get install -y x; } $LOOPEND"
expect two-loops-in-one-run 1 'without exactly one apt-retry loop' "$TMP/twoloops/Dockerfile"

fx commentonly "FROM ubuntu:26.04
# RUN apt-get update
RUN echo 'no apt here; the apt-get word alone is not a step'"
expect nothing-to-check-fails-closed 1 'nothing to check (fail closed)' "$TMP/commentonly/Dockerfile"

fx heredoc "FROM ubuntu:26.04
RUN <<EOT
apt-get update
EOT"
expect heredoc-refused 2 'RUN heredoc' "$TMP/heredoc/Dockerfile"

fx escape '# escape=`
FROM ubuntu:26.04
RUN apt-get update'
expect escape-directive-refused 2 'escape directive' "$TMP/escape/Dockerfile"

# Every apt form the gate must see, one RUN each (line numbers are the RUN's own):
# option VALUE before the verb, exec form, absolute path, add-apt-repository,
# aptitude, dist-upgrade, full-upgrade, upgrade with an option.
fx forms 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN sudo apt-get -o Dpkg::Options::=--force-confold install -y --no-install-recommends x
RUN ["apt-get","update"]
RUN sudo /usr/bin/apt-get update
RUN sudo add-apt-repository -y ppa:x/y
RUN sudo aptitude install -y x
RUN sudo apt-get dist-upgrade -y
RUN sudo apt full-upgrade -y
RUN ["/bin/echo","no apt in this exec-form RUN"]
RUN echo unrelated'
F="$TMP/forms/Dockerfile"
expect_all unwrapped-forms 1 "$F" \
  "$F:3: apt/get.docker.com RUN without exactly one" \
  "$F:4: exec-form RUN runs apt" \
  "$F:5: apt/get.docker.com RUN without exactly one" \
  "$F:6: apt/get.docker.com RUN without exactly one" \
  "$F:7: apt/get.docker.com RUN without exactly one" \
  "$F:8: apt/get.docker.com RUN without exactly one" \
  "$F:9: apt/get.docker.com RUN without exactly one" \
  'checked 7 apt RUN(s) of 9 RUN(s)'

# The same forms wrapped: options and paths inside the loop pass; add-apt-repository
# counts as an update (rm lists required). Exec form never passes.
fx forms-wrapped 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN '"$SRC"' && until { sudo /usr/bin/apt-get -o Dpkg::Options::=--force-confold install -y --no-install-recommends x; } '"$LOOPEND"' && apt_retry_done
RUN '"$SRC"' && until { sudo add-apt-repository -y ppa:x/y; } '"$LOOPEND"' && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*
RUN '"$SRC"' && until { sudo apt-get dist-upgrade -y; } '"$LOOPEND"' && apt_retry_done'
expect forms-wrapped 0 'checked 3 apt RUN(s) of 3 RUN(s)' "$TMP/forms-wrapped/Dockerfile"

# Each form the gate once let through, ALONE in a Dockerfile whose line 3 is a valid
# looped RUN (a file with only the bypass fails on "checked 0" and hides it): the
# bypass RUN on line 4 must be reported, and the file must count 2 apt RUNs.
GOODRUN="RUN $SRC && until { sudo apt-get update; } $LOOPEND && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*"
i=0
while IFS= read -r form; do
  [ -n "$form" ] || continue
  i=$((i + 1))
  fx "bypass$i" "ARG BASE_IMAGE
FROM \${BASE_IMAGE}:26.04
$GOODRUN
RUN $form"
  F="$TMP/bypass$i/Dockerfile"
  expect_all "bypass-next-to-a-valid-loop: RUN $form" 1 "$F" \
    "$F:4: apt/get.docker.com RUN without exactly one" 'checked 2 apt RUN(s) of 2 RUN(s)'
done <<'FORMS'
bash -c 'apt-get update'
bash -c "sudo apt-get update"
apt-get update>/dev/null
apt-get update&&true
sudo apt-get build-dep -y x
sudo apt-get reinstall -y x
sudo apt-get dselect-upgrade -y
apt-get source x
sudo add-apt-repository'ppa:x/y'
curl -fsSL https://GET.DOCKER.COM/ -o /tmp/g.sh && sudo sh /tmp/g.sh
FORMS
[ "$i" = 10 ] || { echo "check-apt-retry-test: ERROR: ran $i bypass fixtures, want 10" >&2; exit 2; }

# The same new forms wrapped pass (the wider terminator, the new verbs and the
# case-folded host do not break a correct loop).
fx newforms-wrapped 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN '"$SRC"' && until { bash -c '"'"'sudo apt-get update>/dev/null'"'"'; } '"$LOOPEND"' && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*
RUN '"$SRC"' && until { sudo apt-get build-dep -y x&&sudo apt-get reinstall -y x; } '"$LOOPEND"' && apt_retry_done
RUN '"$SRC"' && until { curl -fsSL https://GET.DOCKER.COM/ -o /tmp/g.sh && sudo sh /tmp/g.sh; } '"$LOOPEND"' && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*'
expect newforms-wrapped 0 'checked 3 apt RUN(s) of 3 RUN(s)' "$TMP/newforms-wrapped/Dockerfile"

# --no-install-recommends per install command; rm of the lists after an update.
fx hygiene 'ARG BASE_IMAGE
FROM ${BASE_IMAGE}:26.04
RUN '"$SRC"' && until { sudo apt-get update && sudo apt-get install -y x; } '"$LOOPEND"' && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*
RUN '"$SRC"' && until { sudo apt-get update && sudo apt-get install -y --no-install-recommends x && sudo apt install -y y; } '"$LOOPEND"' && apt_retry_done && sudo rm -rf /var/lib/apt/lists/*
RUN '"$SRC"' && until { sudo apt-get update && sudo apt-get install -y --no-install-recommends x; } '"$LOOPEND"' && apt_retry_done
RUN sudo rm -rf /var/lib/apt/lists/* && '"$SRC"' && until { sudo apt-get update; } '"$LOOPEND"' && apt_retry_done'
F="$TMP/hygiene/Dockerfile"
expect_all apt-hygiene 1 "$F" \
  "$F:3: apt install without --no-install-recommends" \
  "$F:4: apt install without --no-install-recommends" \
  "$F:5: the RUN updates the apt lists but does not rm" \
  "$F:6: the RUN updates the apt lists but does not rm" \
  'checked 4 apt RUN(s) of 4 RUN(s)'

# A piped apt RUN needs SHELL -o pipefail in the SAME stage, still in force.
GDRUN="RUN $SRC && until { curl -fsSL https://get.docker.com/ | sudo sh; } $LOOPEND && apt_retry_done && rm -rf /var/lib/apt/lists/*"
fx pipe "FROM ubuntu:26.04
$COPYH
$GDRUN
$PF
$GDRUN
SHELL [\"/bin/bash\", \"-c\"]
$GDRUN
$PF
FROM ubuntu:26.04
$COPYH
$GDRUN
$PF
RUN $SRC && until { apt-get update || true; } $LOOPEND && apt_retry_done && rm -rf /var/lib/apt/lists/*"
F="$TMP/pipe/Dockerfile"
expect_all pipe-needs-pipefail 1 "$F" \
  "$F:3: apt/get.docker.com RUN with a pipe" \
  "$F:7: apt/get.docker.com RUN with a pipe" \
  "$F:11: apt/get.docker.com RUN with a pipe" \
  'checked 5 apt RUN(s) of 5 RUN(s)'
# negative half: line 5 (under pipefail) and 13 (`||` only, no pipe) are NOT reported.
n=$((n + 1))
pout="$("$CHECK" "$F" 2>&1 || true)"
if grep -qE ":(5|13): apt/get.docker.com RUN with a pipe" <<<"$pout"; then
  echo "WRONG pipe-under-pipefail-not-reported: line 5 or 13 was reported:"
  printf '%s\n' "$pout" | sed 's/^/      /'
  wrong=$((wrong + 1))
else
  echo "ok    pipe-under-pipefail-not-reported (lines 5, 13)"
fi

expect missing-file 2 'cannot read' "$TMP/does-not-exist/Dockerfile"

# The real tree passes; each real protected RUN reverted to the pre-apt-retry form fails.
# 3 = base's two apt/get.docker.com RUNs + dotnet's libicu78 RUN; go adds no OS
# package (it inherits base's), so it has no apt RUN and no real-go case.
expect real-tree 0 'checked 3 apt RUN(s)'
mkdir -p "$TMP/real"
for d in base dotnet; do
  mkdir -p "$TMP/real/$d/build"
  cp "$ROOT/$d/Dockerfile" "$TMP/real/$d/Dockerfile"
done
cp "$ROOT/base/build/apt-retry.sh" "$TMP/real/base/build/"
# Every mutation below is checked to have landed, so a real Dockerfile that drifts from
# the sed pattern fails the harness loudly instead of re-testing the unmutated file.
landed() {  # landed WHAT FILE yes|no FIXED-STRING: the mutation must have (not) left it
  if grep -qF -- "$4" "$2"; then [ "$3" = yes ] && return 0; else [ "$3" = no ] && return 0; fi
  echo "HARNESS: the $1 mutation did not land in $2"; exit 1
}
sed -i 's|until { sudo apt-get update|sudo apt-get update; until { sudo apt-get update|' "$TMP/real/dotnet/Dockerfile"
landed unwrapped-update "$TMP/real/dotnet/Dockerfile" yes 'sudo apt-get update; until { sudo apt-get update'
expect real-dotnet-with-an-unwrapped-update 1 'OUTSIDE the apt-retry loop' "$TMP/real/dotnet/Dockerfile"
cp "$ROOT/dotnet/Dockerfile" "$TMP/real/dotnet/Dockerfile"
sed -i 's|do apt_retry_wait "\$?"; done|do :; done|' "$TMP/real/dotnet/Dockerfile"
landed loop-without-wait "$TMP/real/dotnet/Dockerfile" no 'do apt_retry_wait'
expect real-dotnet-loop-without-wait 1 'without exactly one apt-retry loop' "$TMP/real/dotnet/Dockerfile"
grep -q '^COPY --chmod=0644 build/apt-retry.sh' "$TMP/real/base/Dockerfile" || { echo "HARNESS: base has no COPY of the helper to delete"; exit 1; }
sed -i '\|^COPY --chmod=0644 build/apt-retry.sh|d' "$TMP/real/base/Dockerfile"
landed without-copy "$TMP/real/base/Dockerfile" no 'build/apt-retry.sh /usr/local/lib/'
expect real-base-without-copy 1 'before any COPY of the helper' "$TMP/real/base/Dockerfile"
cp "$ROOT/base/Dockerfile" "$TMP/real/base/Dockerfile"
sed -i 's|^SHELL \["/bin/bash", "-o", "pipefail", "-c"\]|SHELL ["/bin/bash", "-c"]|' "$TMP/real/base/Dockerfile"
landed shell-without-pipefail "$TMP/real/base/Dockerfile" no '"-o", "pipefail"'
# The real get.docker.com RUN downloads to a file (no pipe), so it needs no
# pipefail; put the old `curl … | sudo sh` form back to prove the rule still fires.
sed -i 's@--max-time 120 -o /tmp/get-docker.sh https://get.docker.com/ && sudo sh /tmp/get-docker.sh;@--max-time 120 https://get.docker.com/ | sudo sh;@' "$TMP/real/base/Dockerfile"
landed piped-get.docker.com "$TMP/real/base/Dockerfile" yes 'https://get.docker.com/ | sudo sh;'
expect real-base-shell-without-pipefail 1 'RUN with a pipe, but no SHELL' "$TMP/real/base/Dockerfile"
cp "$ROOT/dotnet/Dockerfile" "$TMP/real/dotnet/Dockerfile"
sed -i 's|install -y --no-install-recommends libicu78|install -y libicu78|' "$TMP/real/dotnet/Dockerfile"
landed without-no-install-recommends "$TMP/real/dotnet/Dockerfile" no 'install -y --no-install-recommends libicu78'
expect real-dotnet-without-no-install-recommends 1 'without --no-install-recommends' "$TMP/real/dotnet/Dockerfile"
cp "$ROOT/dotnet/Dockerfile" "$TMP/real/dotnet/Dockerfile"
sed -i 's|&& sudo rm -rf /var/lib/apt/lists/\*||' "$TMP/real/dotnet/Dockerfile"
landed without-rm-lists "$TMP/real/dotnet/Dockerfile" no 'sudo rm -rf /var/lib/apt/lists/'
expect real-dotnet-without-rm-lists 1 'does not rm -rf /var/lib/apt/lists' "$TMP/real/dotnet/Dockerfile"

echo "check-apt-retry-test: $n case(s), $wrong wrong"
[ "$n" -gt 0 ] && [ "$wrong" -eq 0 ]
