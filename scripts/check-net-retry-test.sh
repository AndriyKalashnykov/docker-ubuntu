#!/usr/bin/env bash
# Offline RED/GREEN proof of scripts/check-net-retry.sh (part of `make lint`):
# fixture workflows and Makefiles (written into a mktemp dir, outside the repo) that
# the gate must pass (rc 0) or fail (rc 1, with the named reason) or refuse (rc 2);
# the real tree (rc 0); copies of the real tree with one wrapper, one
# skip-setup-trivy or one marker removed (rc 1); and corpus starvation (empty
# inputs: rc 1 with a reason). Also: the backstop verb list over workflow run:
# scripts (each verb, the helper exemption and its limits), the command-position
# model (every prefix, in a workflow and in a Makefile) and the steps keys the
# parser refuses (quoted, anchored, flow, a job with zero parsed steps). Each case prints ok/WRONG; any WRONG, or zero cases,
# exits 1.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
CHECK="$ROOT/scripts/check-net-retry.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# Tokens composed at run time, so this file holds no literal of the forms the gate
# flags in a Makefile.
DK="dock""er" PS="pu""sh" NM="# ""net:"

n=0 wrong=0
# expect NAME RC PATTERN ARGS...: run the gate; rc must equal RC and the output
# must contain PATTERN (fixed string; '' = any).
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

mk() { printf '%b\n' "$2" >"$TMP/$1.mk"; }
GOODMK="$TMP/good.mk"
printf 'all:\n\t@./scripts/%s-%s-retry.sh img:t\n\t@# %s %s in a comment line is not a command\n' "$DK" "$PS" "$DK" "$PS" >"$GOODMK"
# wf NAME BODY: a workflow dir holding one file with BODY.
wf() { mkdir -p "$TMP/$1"; printf '%s\n' "$2" >"$TMP/$1/ci.yml"; }
# Steps (6-space items, 8-space keys) for the fixtures.
CHECKOUT="      - name: Checkout
        $NM internal-retry actions/checkout retries git fetch 3x
        uses: actions/checkout@v7"
INSTALL="      - name: Install trivy
        $NM retry-helper
        run: |
          scripts/install-tool.sh trivy v0.77.0
          scripts/retry.sh -- trivy image --download-db-only"
TRIVY_VULN="      - name: scan
        $NM none (DB prefetched)
        env:
          TRIVY_SKIP_DB_UPDATE: 'true'
        uses: aquasecurity/trivy-action@abc
        with:
          skip-setup-trivy: true
          scanners: vuln"
head_() { printf 'name: x\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n'; }

wf good "$(head_)
$CHECKOUT
$INSTALL
$TRIVY_VULN
      - name: lint
        $NM none
        run: make lint"
expect good 0 'steps marked 4 of 4 in 1 file(s)' --workflows "$TMP/good" --makefile "$GOODMK"
expect good-counts-trivy 0 'trivy-action steps with skip-setup-trivy + install 1 of 1' --workflows "$TMP/good" --makefile "$GOODMK"
expect good-counts-helper 0 'retry-helper calls verified 1 of 1' --workflows "$TMP/good" --makefile "$GOODMK"
expect good-counts-push 0 'Makefile recipe lines calling a helper 1, bare push/pull 0' --workflows "$TMP/good" --makefile "$GOODMK"

wf unmarked "$(head_)
$CHECKOUT
      - name: lint
        run: make lint"
expect unmarked-step 1 "no '# net: <class>' marker" --workflows "$TMP/unmarked" --makefile "$GOODMK"

wf notfirst "$(head_)
      - name: lint
        if: always()
        $NM none
        run: make lint"
expect marker-not-first 1 'must be the first line inside the step' --workflows "$TMP/notfirst" --makefile "$GOODMK"

wf twice "$(head_)
      - name: lint
        $NM none
        $NM retry-helper
        run: scripts/retry.sh -- make lint"
expect two-markers 1 "has 2 '# net:' markers" --workflows "$TMP/twice" --makefile "$GOODMK"

wf malformed "$(head_)
      - name: lint
        $NM maybe
        run: make lint"
expect malformed-class 1 'malformed marker' --workflows "$TMP/malformed" --makefile "$GOODMK"
wf noevidence "$(head_)
      - name: lint
        $NM internal-retry
        run: make lint"
expect internal-retry-without-evidence 1 'malformed marker' --workflows "$TMP/noevidence" --makefile "$GOODMK"
wf noreason "$(head_)
      - name: lint
        $NM single-shot
        run: make lint"
expect single-shot-without-reason 1 'malformed marker' --workflows "$TMP/noreason" --makefile "$GOODMK"

wf helpernone "$(head_)
      - name: push
        $NM retry-helper
        run: $DK $PS img:t"
expect retry-helper-calls-nothing 1 'marked retry-helper but calls none' --workflows "$TMP/helpernone" --makefile "$GOODMK"
wf helpercomment "$(head_)
      - name: push
        $NM retry-helper
        run: |
          # scripts/retry.sh is named only in this comment
          $DK $PS img:t"
expect retry-helper-only-in-comment 1 'marked retry-helper but calls none' --workflows "$TMP/helpercomment" --makefile "$GOODMK"
wf helperprefix "$(head_)
      - name: push
        $NM retry-helper
        run: ./myscripts/retry.sh -- x"
expect retry-helper-other-path 1 'marked retry-helper but calls none' --workflows "$TMP/helperprefix" --makefile "$GOODMK"

wf noskip "$(head_)
$INSTALL
      - name: scan
        $NM none
        uses: aquasecurity/trivy-action@abc
        with:
          scanners: secret"
expect trivy-without-skip-setup 1 'trivy-action without skip-setup-trivy: true' --workflows "$TMP/noskip" --makefile "$GOODMK"
wf noinstall "$(head_)
$TRIVY_VULN"
expect trivy-without-install 1 'no earlier scripts/install-tool.sh trivy step in this job' --workflows "$TMP/noinstall" --makefile "$GOODMK"
wf installafter "$(head_)
$TRIVY_VULN
$INSTALL"
expect trivy-install-after 1 'no earlier scripts/install-tool.sh trivy step in this job' --workflows "$TMP/installafter" --makefile "$GOODMK"
wf installotherjob "$(head_)
$INSTALL
  k:
    runs-on: ubuntu-latest
    steps:
$TRIVY_VULN"
expect trivy-install-in-other-job 1 'no earlier scripts/install-tool.sh trivy step in this job' --workflows "$TMP/installotherjob" --makefile "$GOODMK"
wf nodbskip "$(head_)
$INSTALL
      - name: scan
        $NM none
        uses: aquasecurity/trivy-action@abc
        with:
          skip-setup-trivy: true
          scanners: vuln"
expect vuln-without-skip-db-update 1 "without TRIVY_SKIP_DB_UPDATE: 'true'" --workflows "$TMP/nodbskip" --makefile "$GOODMK"
wf noprefetch "$(head_)
      - name: Install trivy
        $NM retry-helper
        run: scripts/install-tool.sh --verify-signature trivy v0.77.0
$TRIVY_VULN"
expect vuln-without-db-prefetch 1 'no earlier DB prefetch' --workflows "$TMP/noprefetch" --makefile "$GOODMK"
# Rule (c): no scanners input = the action's default (vuln,secret) = vuln.
wf noscanners "$(head_)
$INSTALL
      - name: scan
        $NM none
        uses: aquasecurity/trivy-action@abc
        with:
          skip-setup-trivy: true"
expect trivy-no-scanners-is-vuln 1 "no scanners: input; the action's default includes vuln" --workflows "$TMP/noscanners" --makefile "$GOODMK"
wf installother "$(head_)
      - name: Install cosign
        $NM retry-helper
        run: scripts/install-tool.sh cosign v3.1.5
      - name: scan
        $NM none
        uses: aquasecurity/trivy-action@abc
        with:
          skip-setup-trivy: true
          scanners: secret"
expect trivy-install-of-other-tool 1 'no earlier scripts/install-tool.sh trivy step in this job' --workflows "$TMP/installother" --makefile "$GOODMK"

# Backstop (d): a network command in a run: script, not run by a helper, fails
# whatever the step's marker says.
# net1 NAME MARK SCRIPT_LINES: one step, marker MARK, block run: of SCRIPT_LINES.
net1() {
  local body
  body="$(printf '%s\n' "$3" | sed 's/^/          /')"
  wf "$1" "$(head_)
      - name: s
        $NM $2
        run: |
$body"
}
BS="not run by a helper (backstop list)"
net1 none-push none "$DK $PS img:t"
expect backstop-none-step-push 1 "$BS" --workflows "$TMP/none-push" --makefile "$GOODMK"
net1 beside retry-helper "scripts/retry.sh -- make x
$DK $PS img:t"
expect backstop-bare-push-beside-helper 1 "$BS" --workflows "$TMP/beside" --makefile "$GOODMK"
net1 after-helper retry-helper "scripts/retry.sh -- make x && $DK $PS img:t"
expect backstop-push-after-helper-command 1 "$BS" --workflows "$TMP/after-helper" --makefile "$GOODMK"
CS="cos""ign" CR="cra""ne" OR="or""as" SK="sko""peo" HM="he""lm" WG="wg""et" CU="cu""rl"
i=0
while IFS='|' read -r label cmd; do
  i=$((i + 1))
  net1 "verb$i" none "$cmd"
  expect "backstop-verb-$label" 1 "$BS" --workflows "$TMP/verb$i" --makefile "$GOODMK"
done <<VERBS
push|$DK $PS img:t
image-push|$DK image $PS img:t
pull|$DK pull img:t
login|$DK login ghcr.io -u x --password-stdin
imagetools|$DK buildx imagetools inspect img:t
cosign-sign|$CS sign --yes img@sha256:x
cosign-verify-blob|$CS verify-blob --bundle b f
crane|$CR digest img:t
oras|$OR pull img:t
skopeo|$SK copy a b
helm-push|$HM push c.tgz oci://x
helm-pull|$HM pull oci://x/c
wget|$WG -q https://x/y
curl-no-retry|$CU -fsSL https://x/y -o y
VERBS
# The command-position model: each prefix in front of the tool.
i=0
while IFS='|' read -r label cmd; do
  i=$((i + 1))
  net1 "pos$i" none "$cmd"
  expect "position-wf-$label" 1 "$BS" --workflows "$TMP/pos$i" --makefile "$GOODMK"
  mk "pos$i" "all:\n\t$cmd"
  expect "position-mk-$label" 1 "'$DK push/pull' at a command position" --workflows "$TMP/good" --makefile "$TMP/pos$i.mk"
done <<PREFIXES
env-assign|FOO=1 $DK $PS img:t
sudo|sudo $DK $PS img:t
if-then|if $DK $PS img:t; then :; fi
then|if true; then $DK $PS img:t; fi
bang|! $DK $PS img:t
timeout|timeout 60 $DK $PS img:t
command|command $DK $PS img:t
exec|exec $DK $PS img:t
env|env A=1 $DK $PS img:t
xargs|echo img:t | xargs -n1 $DK $PS
make-var|\$(DOCKER) $PS img:t
brace-var|\${DOCKER} $PS img:t
plain-var|\$DOCKER $PS img:t
quoted-tool|"$DK" $PS img:t
abs-path|/usr/bin/$DK $PS img:t
global-opt|$DK --context ci $PS img:t
subshell|( $DK $PS img:t )
PREFIXES
# Allowed: through a helper in the same command, a quoted bash -c under a helper,
# curl with --retry, a message, a word that only contains the tool name.
net1 ok-helper retry-helper "scripts/retry.sh -- $DK $PS img:t"
expect backstop-helper-same-command 0 '0 bare network command(s)' --workflows "$TMP/ok-helper" --makefile "$GOODMK"
net1 ok-bashc retry-helper "scripts/retry.sh --name x -- bash -c 'echo t | $DK login ghcr.io -u u --password-stdin'"
expect backstop-helper-bash-c 0 '0 bare network command(s)' --workflows "$TMP/ok-bashc" --makefile "$GOODMK"
net1 ok-curl none "cu""rl --retry 3 --retry-all-errors -fsSL https://x/y -o y"
expect backstop-curl-with-retry 0 '0 bare network command(s)' --workflows "$TMP/ok-curl" --makefile "$GOODMK"
net1 ok-echo none "echo \"run $DK $PS later\"
printf '%s\\n' \"$DK pull is retried\""
expect backstop-echo-message 0 '0 bare network command(s)' --workflows "$TMP/ok-echo" --makefile "$GOODMK"
net1 ok-word none "my$DK $PS img:t
$DK-compose $PS
$DK system df"
expect backstop-not-the-tool 0 '0 bare network command(s)' --workflows "$TMP/ok-word" --makefile "$GOODMK"
wf ok-inline "$(head_)
      - name: s
        $NM retry-helper
        run: scripts/docker-pull-retry.sh img:t"
expect backstop-inline-run 0 'backstop: 1 run: scripts, 1 helper command(s), 0 bare' --workflows "$TMP/ok-inline" --makefile "$GOODMK"
wf bad-inline "$(head_)
      - name: s
        $NM none
        run: $DK pull img:t"
expect backstop-inline-run-bare 1 "$BS" --workflows "$TMP/bad-inline" --makefile "$GOODMK"

# (f) steps keys the parser does not read fail; so does a job with zero steps.
GOODJOB="$(head_)
$CHECKOUT"
wf quoted "$GOODJOB
  k:
    runs-on: ubuntu-latest
    \"steps\":
      - run: $DK $PS img:t"
expect steps-quoted-key 1 "a 'steps' key this gate cannot parse" --workflows "$TMP/quoted" --makefile "$GOODMK"
wf anchored "$GOODJOB
  k:
    runs-on: ubuntu-latest
    steps: &s
      - run: $DK $PS img:t"
expect steps-anchored-key 1 "a 'steps' key this gate cannot parse" --workflows "$TMP/anchored" --makefile "$GOODMK"
wf flow "$GOODJOB
  k:
    runs-on: ubuntu-latest
    steps: [{run: make lint}]"
expect steps-flow-style 1 "a 'steps' key this gate cannot parse" --workflows "$TMP/flow" --makefile "$GOODMK"
mkdir -p "$TMP/zerosteps"
printf '%s\n' "$GOODJOB" >"$TMP/zerosteps/a.yml"
printf 'name: y\non: push\njobs:\n  k:\n    runs-on: ubuntu-latest\n    steps:\n  - run: make lint\n' >"$TMP/zerosteps/b.yml"
expect steps-runs-on-zero-steps 1 'has a runs-on: job but zero parsed steps' --workflows "$TMP/zerosteps" --makefile "$GOODMK"

# Makefile: a push at a command position, in each spelling, fails.
mk bare "all:\n\t@$DK $PS img:t"
expect mk-bare-push 1 "'$DK push/pull' at a command position" --workflows "$TMP/good" --makefile "$TMP/bare.mk"
mk abspath "all:\n\t/usr/bin/$DK $PS img:t"
expect mk-abs-path 1 'at a command position' --workflows "$TMP/good" --makefile "$TMP/abspath.mk"
mk globalopt "all:\n\t$DK --context ci $PS img:t"
expect mk-global-option 1 'at a command position' --workflows "$TMP/good" --makefile "$TMP/globalopt.mk"
mk imagepush "all:\n\t$DK image $PS img:t"
expect mk-image-push 1 'at a command position' --workflows "$TMP/good" --makefile "$TMP/imagepush.mk"
mk afterand "all:\n\ttrue && $DK $PS img:t"
expect mk-after-and 1 'at a command position' --workflows "$TMP/good" --makefile "$TMP/afterand.mk"
mk continued "all:\n\t@echo start; \\\\\n\t\t$DK $PS img:t"
expect mk-continuation 1 'at a command position' --workflows "$TMP/good" --makefile "$TMP/continued.mk"
mk comment "all:\n\t@# $DK $PS img:t\n# $DK $PS img:t\n\t@true"
expect mk-comment-ok 0 'bare push/pull 0' --workflows "$TMP/good" --makefile "$TMP/comment.mk"

# --- every list item is a step (S2): flow mappings, quoted keys, keyless items ---
wf flowitem "$(head_)
$CHECKOUT
      - {name: a, run: $DK $PS img:t}"
expect step-flow-mapping 1 "a flow-mapping step" --workflows "$TMP/flowitem" --makefile "$GOODMK"
expect step-flow-mapping-counted 1 'steps marked 1 of 2' --workflows "$TMP/flowitem" --makefile "$GOODMK"
wf quotedrun "$(head_)
$CHECKOUT
      - name: a
        \"run\": $DK $PS img:t"
expect step-quoted-run-key 1 "a quoted run/uses key" --workflows "$TMP/quotedrun" --makefile "$GOODMK"
wf quoteduses "$(head_)
$CHECKOUT
      - name: a
        'uses': actions/x@v1"
expect step-quoted-uses-key 1 "a quoted run/uses key" --workflows "$TMP/quoteduses" --makefile "$GOODMK"
wf keyless "$(head_)
$CHECKOUT
      - name: a
        if: always()"
expect step-without-run-or-uses 1 "a step with no run: or uses: key" --workflows "$TMP/keyless" --makefile "$GOODMK"
# S4: extra spaces after the dash: the keys sit at the column after them.
wf widedash "$(head_)
      -   name: s
          $NM none
          run: $DK $PS img:t"
expect step-wide-dash-scanned 1 "$BS" --workflows "$TMP/widedash" --makefile "$GOODMK"
wf widedash-ok "$(head_)
      -   name: s
          $NM none
          run: make lint"
expect step-wide-dash-ok 0 'steps marked 1 of 1' --workflows "$TMP/widedash-ok" --makefile "$GOODMK"

# --- S6/S7: a helper counts only at a command position; messages with $( ---------
net1 helper-after none "$DK $PS img:t scripts/retry.sh"
expect backstop-helper-after-the-command 1 "$BS" --workflows "$TMP/helper-after" --makefile "$GOODMK"
# A helper at a command position but AFTER the network command does not run it.
net1 helper-later none "$DK $PS img:t \$(scripts/retry.sh -- true)"
expect backstop-helper-later-in-command 1 "$BS" --workflows "$TMP/helper-later" --makefile "$GOODMK"
net1 helper-assign none "H=scripts/retry.sh $DK $PS img:t"
expect backstop-helper-in-assignment 1 "$BS" --workflows "$TMP/helper-assign" --makefile "$GOODMK"
net1 echo-subst none "echo \"\$($DK $PS img:t)\""
expect backstop-echo-command-substitution 1 "$BS" --workflows "$TMP/echo-subst" --makefile "$GOODMK"
net1 echo-backtick none "echo \"\`$DK $PS img:t\`\""
expect backstop-echo-backtick 1 "$BS" --workflows "$TMP/echo-backtick" --makefile "$GOODMK"
net1 curl-retry0 none "$CU --retry 0 -fsSL https://x/y -o y"
expect backstop-curl-retry-0 1 "$BS" --workflows "$TMP/curl-retry0" --makefile "$GOODMK"
net1 curl-retry-eq0 none "$CU --retry=0 -fsSL https://x/y -o y"
expect backstop-curl-retry-eq-0 1 "$BS" --workflows "$TMP/curl-retry-eq0" --makefile "$GOODMK"
net1 helper-subst retry-helper "d=\"\$(scripts/retry.sh -- $DK $PS img:t)\""
expect backstop-helper-in-substitution 0 '0 bare network command(s)' --workflows "$TMP/helper-subst" --makefile "$GOODMK"
net1 helper-assign-marker retry-helper "H=scripts/retry.sh make x"
expect retry-helper-only-assigned 1 'marked retry-helper but calls none' --workflows "$TMP/helper-assign-marker" --makefile "$GOODMK"

# --- S8: a pipe INTO a helper (its stdin is consumed by attempt 1) -----------------
net1 pipe-in retry-helper "printf x | scripts/retry.sh -- cat"
expect pipe-into-helper-wf 1 'a pipe feeds a helper' --workflows "$TMP/pipe-in" --makefile "$GOODMK"
net1 pipe-or retry-helper "false || scripts/retry.sh -- make x"
expect or-is-not-a-pipe 0 'PASS' --workflows "$TMP/pipe-or" --makefile "$GOODMK"
mk pipein "all:\n\t@printf x | ./scripts/retry.sh -- cat"
expect pipe-into-helper-mk 1 'a pipe feeds a helper' --workflows "$TMP/good" --makefile "$TMP/pipein.mk"

# --- 6b: Makefile pulls; the run-image define is exempt by name --------------------
mk mkpull "all:\n\t@$DK pull img:t"
expect mk-bare-pull 1 "'$DK push/pull' at a command position" --workflows "$TMP/good" --makefile "$TMP/mkpull.mk"
mk mkpullhelper "all:\n\t@scripts/$DK-pull-retry.sh img:t"
expect mk-pull-through-helper 0 'bare push/pull 0' --workflows "$TMP/good" --makefile "$TMP/mkpullhelper.mk"
mk runimage "define run-image\n\t@if ! $DK pull -- \"\$\$ref\"; then exit 1; fi\nendef\nall:\n\t@true"
expect mk-run-image-pull-exempt 0 'exempt run-image pull 1' --workflows "$TMP/good" --makefile "$TMP/runimage.mk"
mk otherdefine "define other\n\t@$DK pull -- x\nendef\nall:\n\t@true"
expect mk-other-define-pull 1 "'$DK push/pull' at a command position" --workflows "$TMP/good" --makefile "$TMP/otherdefine.mk"
mk runimagepush "define run-image\n\t@$DK $PS x\nendef\nall:\n\t@true"
expect mk-run-image-push-not-exempt 1 "'$DK push/pull' at a command position" --workflows "$TMP/good" --makefile "$TMP/runimagepush.mk"

# --- 6b: scripts/*.sh at a strict command position ---------------------------------
# sc NAME FILE BODY: a scripts dir holding FILE with BODY (plus nothing else).
sc() { mkdir -p "$TMP/sc-$1"; printf '%s\n' "$3" >"$TMP/sc-$1/$2"; }
SCBAD="at a command position, not run by a helper"
sc pull a.sh "#!/bin/sh
$DK pull img:t"
expect sc-bare-pull 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-pull"
sc ifpush a.sh "if ! $DK $PS img:t; then exit 1; fi"
expect sc-if-push 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-ifpush"
sc subst a.sh "d=\"\$($DK pull img:t)\""
expect sc-in-substitution 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-subst"
sc sudo a.sh "sudo -E $DK pull img:t"
expect sc-sudo-option-pull 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-sudo"
sc sudo2 a.sh "sudo $DK pull img:t"
expect sc-sudo-pull 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-sudo2"
sc helper a.sh "scripts/$DK-pull-retry.sh img:t
x=\"\$(scripts/retry.sh -- $CR digest img:t)\""
expect sc-through-helpers 0 'scripts scanned 1 of 1' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-helper"
sc words a.sh "echo \"run $DK pull img:t later\"
fail \"$CU not found\"
command -v $CU >/dev/null
grep -q '$DK pull --' f
$CU --retry \"\$N\" -fsSL https://x/y"
expect sc-words-not-commands 0 'scripts scanned 1 of 1 (docker-pull-retry.sh, docker-push-retry.sh, retry.sh and *-test.sh exempt), bare 0' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-words"
sc curl0 a.sh "$CU --retry 0 -fsSL https://x/y"
expect sc-curl-retry-0 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-curl0"
sc pipe a.sh "printf x | scripts/retry.sh -- cat"
expect sc-pipe-into-helper 1 'a pipe feeds a helper' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-pipe"
mkdir -p "$TMP/sc-exempt"; printf '%s\n' "$DK pull x" >"$TMP/sc-exempt/retry.sh"; printf '%s\n' "$DK pull x" >"$TMP/sc-exempt/foo-test.sh"
printf '%s\n' "true" >"$TMP/sc-exempt/a.sh"
expect sc-helpers-and-tests-exempt 0 'scripts scanned 1 of 3' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-exempt"
rm "$TMP/sc-exempt/a.sh"
expect sc-starved 1 '0 scripts to scan' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-exempt"
# The denominator is non-comment LINES: emptied scripts fail closed, not "1 of 1".
expect sc-line-count-printed 0 'bare 0, in 2 non-comment line(s)' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-helper"
mkdir -p "$TMP/sc-empty"; : >"$TMP/sc-empty/a.sh"; printf '#!/bin/sh\n# only a comment\n\n' >"$TMP/sc-empty/b.sh"
expect sc-emptied-scripts-fail-closed 1 '0 non-comment lines in the 2 script(s) to scan' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-empty"
cp -r "$ROOT/scripts" "$TMP/sc-real"
printf '%s\n' "$DK pull mirror.gcr.io/x:1" >>"$TMP/sc-real/smoke-image.sh"
expect sc-real-injected-pull 1 "smoke-image.sh: '$DK push/pull/login' at a command position" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-real"
cp -r "$ROOT/scripts" "$TMP/sc-real-empty"
for f in "$TMP/sc-real-empty"/*.sh; do : >"$f"; done
expect sc-real-emptied-fail-closed 1 '0 non-comment lines in the 12 script(s)' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-real-empty"

# --- round 4 S1: a helper named inside a quoted string runs nothing ---------------
TV="tri""vy"
net1 helper-in-string retry-helper "$TV image --download-db-only || echo \"::error::download failed (scripts/retry.sh exit \$?)\""
expect helper-in-dq-string-is-not-a-call 1 'marked retry-helper but calls none' --workflows "$TMP/helper-in-string" --makefile "$GOODMK"
wf prefetch-in-string "$(head_)
      - name: Install trivy
        $NM retry-helper
        run: |
          scripts/install-tool.sh trivy v0.77.0
          $TV image --download-db-only || echo \"::error::download failed (scripts/retry.sh exit \$?)\"
$TRIVY_VULN"
expect prefetch-helper-in-string-is-not-a-prefetch 1 'no earlier DB prefetch' --workflows "$TMP/prefetch-in-string" --makefile "$GOODMK"
net1 helper-sq-string retry-helper "echo '(scripts/retry.sh)'"
expect helper-in-sq-string-is-not-a-call 1 'marked retry-helper but calls none' --workflows "$TMP/helper-sq-string" --makefile "$GOODMK"
net1 push-after-string none "FOO=\"(scripts/retry.sh\" $DK $PS x"
expect backstop-push-after-helper-string 1 "$BS" --workflows "$TMP/push-after-string" --makefile "$GOODMK"
net1 helper-subst-in-dq retry-helper "echo \"digest: \$(scripts/retry.sh -- $DK $PS img:t)\""
expect helper-in-substitution-in-dq-counts 0 '0 bare network command(s)' --workflows "$TMP/helper-subst-in-dq" --makefile "$GOODMK"
# The scripts scan: install-tool.sh and publish-image.sh are scanned now.
sc pubscan publish-image.sh "$DK $PS x"
expect sc-publish-image-scanned 1 "publish-image.sh: '$DK push/pull/login' at a command position" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-pubscan"
sc itscan install-tool.sh "echo \"ERROR: download failed (scripts/retry.sh exit \$rc)\" >&2
die \"cannot ($DK $PS y)\""
expect sc-install-tool-scanned-message-ok 0 'scripts scanned 1 of 1' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-itscan"

# --- round 4 S2: run : (space before the colon) and multi-line scalars ----------
wf run-space "$(head_)
      - name: s
        $NM none
        run : $DK $PS x"
expect run-space-before-colon-scanned 1 "$BS" --workflows "$TMP/run-space" --makefile "$GOODMK"
wf run-plain-ml "$(head_)
      - name: s
        $NM none
        run: true &&
          $DK $PS x"
expect run-plain-multiline-scanned 1 "$BS" --workflows "$TMP/run-plain-ml" --makefile "$GOODMK"
wf run-dq-ml "$(head_)
      - name: s
        $NM none
        run: \"true &&
          $DK $PS x\""
expect run-quoted-multiline-refused 1 'a quoted run: scalar continued over several lines' --workflows "$TMP/run-dq-ml" --makefile "$GOODMK"
wf run-sq-ml "$(head_)
      - name: s
        $NM none
        run: 'true &&
          $DK $PS x'"
expect run-sq-multiline-refused 1 'a quoted run: scalar continued over several lines' --workflows "$TMP/run-sq-ml" --makefile "$GOODMK"
wf run-plain-ml-ok "$(head_)
      - name: s
        $NM retry-helper
        run: scripts/retry.sh --
          $DK $PS x"
expect run-plain-multiline-helper-ok 0 '0 bare network command(s)' --workflows "$TMP/run-plain-ml-ok" --makefile "$GOODMK"

# --- round 4 S3: strict scripts scan: case arms, quoted and backslashed tool words
i=0
while IFS='|' read -r label cmd; do
  i=$((i + 1))
  sc "strict$i" a.sh "$cmd"
  expect "sc-strict-$label" 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-strict$i"
done <<STRICT
case-arm|case \$x in p) $DK $PS y ;; esac
dq-tool|"$DK" $PS y
sq-tool|'$DK' $PS y
backslash-tool|\\$DK $PS y
STRICT

# --- round 5 Q1: a helper inside $( ), backticks or ( ) runs only what is inside -
net1 q1-subst-assign none "TOKEN=\"\$(scripts/retry.sh -- gh auth token)\" $DK login ghcr.io"
expect wf-helper-in-subst-does-not-cover-after 1 "$BS" --workflows "$TMP/q1-subst-assign" --makefile "$GOODMK"
net1 q1-subst-first none "\$(scripts/retry.sh true) $DK $PS img:t"
expect wf-helper-subst-then-push 1 "$BS" --workflows "$TMP/q1-subst-first" --makefile "$GOODMK"
net1 q1-bt-first none "\`scripts/retry.sh true\` $DK $PS img:t"
expect wf-helper-backtick-then-push 1 "$BS" --workflows "$TMP/q1-bt-first" --makefile "$GOODMK"
net1 q1-inside none "d=\"\$(scripts/retry.sh -- $DK $PS img:t)\" && echo \"\$d\""
expect wf-helper-subst-covers-inside 0 '0 bare network command(s)' --workflows "$TMP/q1-inside" --makefile "$GOODMK"
sc q1a a.sh "TOKEN=\"\$(scripts/retry.sh -- gh auth token)\" $DK login ghcr.io"
expect sc-helper-in-subst-does-not-cover-after 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q1a"
sc q1b a.sh "\$(scripts/retry.sh true) $DK $PS img:t"
expect sc-helper-subst-then-push 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q1b"

# --- round 5 Q2/Q6: one-line quoted run: scalars ----------------------------------
# A literal backslash-t, which YAML decodes into a TAB.
wf q2-dq-esc "$(head_)
      - name: s
        $NM none
        run: \"echo hi;\\t$DK $PS img:t\""
expect run-dq-backslash-refused 1 'a double-quoted run: scalar with a backslash escape' --workflows "$TMP/q2-dq-esc" --makefile "$GOODMK"
wf q6-dq-comment "$(head_)
      - name: s
        $NM none
        run: \"echo hi\" # a comment"
expect run-dq-trailing-comment-ok 0 'PASS' --workflows "$TMP/q6-dq-comment" --makefile "$GOODMK"
wf q6-dq-junk "$(head_)
      - name: s
        $NM none
        run: \"echo hi\" junk"
expect run-dq-trailing-text-refused 1 "text after a quoted run: scalar's closing quote" --workflows "$TMP/q6-dq-junk" --makefile "$GOODMK"
wf q2-sq-decoded "$(head_)
      - name: s
        $NM none
        run: 'echo ''a'' ; $DK $PS img:t' # c"
expect run-sq-decoded-scanned 1 "$BS" --workflows "$TMP/q2-sq-decoded" --makefile "$GOODMK"
net1 q6-brace retry-helper "{ scripts/retry.sh $DK $PS img:t; }"
expect wf-helper-after-brace 0 '0 bare network command(s)' --workflows "$TMP/q6-brace" --makefile "$GOODMK"

# --- round 5 Q4: $'...' (ANSI-C quoting: a backslash escapes the next character) -
net1 q4-ansi none ": \$'\\' (scripts/retry.sh' ; $DK $PS img:t"
expect wf-ansi-c-quote-modelled 1 "$BS" --workflows "$TMP/q4-ansi" --makefile "$GOODMK"
sc q4 a.sh ": \$'\\' (scripts/retry.sh' ; $DK $PS img:t"
expect sc-ansi-c-quote-modelled 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q4"

# --- round 5 Q5: a heredoc body is data (its quotes do not desync the scan) -------
# The workflow scan flags a tool word anywhere, so the desync shows on the pipe
# check: with the body's apostrophe opening a quote, the pipe into the helper
# below was inside "a string".
net1 q5-heredoc none "cat <<EOF
it's data
EOF
printf x | scripts/retry.sh -- cat"
expect wf-heredoc-apostrophe-then-pipe 1 'a pipe feeds a helper' --workflows "$TMP/q5-heredoc" --makefile "$GOODMK"
sc q5 a.sh "cat <<-EOF >f
	it's data
	EOF
$DK $PS img:t"
expect sc-heredoc-apostrophe-then-push 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q5"
sc q5data a.sh "cat <<'EOF'
$DK $PS img:t
EOF"
# Round 6 H1: a data body is scanned too, line by line (round 5 dropped it, which
# hid every body fed to a program out of the gate's sight).
expect sc-heredoc-data-body-scanned 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q5data"
sc q5shell a.sh "bash -s <<'EOS'
$DK $PS img:t
EOS"
expect sc-heredoc-fed-to-shell-scanned 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q5shell"
sc q5noterm a.sh "cat <<EOF
$DK $PS img:t"
expect sc-heredoc-unterminated-scanned 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q5noterm"
# The gate's own Python heredoc: a pull after it is still seen.
mkdir -p "$TMP/sc-self"; cp "$ROOT/scripts/check-net-retry.sh" "$TMP/sc-self/"
printf '%s\n' "$DK pull x" >>"$TMP/sc-self/check-net-retry.sh"
expect sc-after-own-heredoc-scanned 1 "check-net-retry.sh: '$DK push/pull/login' at a command position" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-self"

# --- round 6 H1: heredoc bodies are scanned line by line; each probe hid a push --
# h6 LABEL BODY: the same lines as a script (strict scan) and as a workflow run:.
h6() {
  i=$((i + 1))
  sc "h6-$i" a.sh "$2"
  expect "sc-h6-$1" 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-h6-$i"
  net1 "h6-$i" none "$2"
  expect "wf-h6-$1" 1 "$BS" --workflows "$TMP/h6-$i" --makefile "$GOODMK"
}
i=0
h6 quoted-body-ends-in-backslash "cat <<'EOF'
it's data \\
EOF
$DK $PS img:t"
h6 dashed-delimiter "cat <<END-OF-FILE
it's data
END-OF-FILE
$DK $PS img:t"
h6 shift-in-arith-then-fi "if true; then
x=\$((1<<fi))
$DK $PS img:t
fi"
h6 spaced-shift-in-arith-then-done "for n in 1; do
y=\$(( 1 << done ))
$DK $PS img:t
done"
h6 arith-command-shift "if true; then
((z = 1<<fi))
$DK $PS img:t
fi"
h6 pipe-to-sh-after-terminator "cat <<EOF |
$DK $PS img:t
EOF
sh"
h6 brace-group-to-bash "{ cat <<EOF
$DK $PS img:t
EOF
} | bash"
h6 dot-dev-stdin ". /dev/stdin <<EOF
$DK $PS img:t
EOF"
h6 source-dev-stdin "source /dev/stdin <<EOF
$DK $PS img:t
EOF"
h6 dollar-shell "\"\$SHELL\" -s <<EOF
$DK $PS img:t
EOF"
h6 subst-then-eval "x=\$(cat <<EOF
$DK $PS img:t
EOF
)
eval \"\$x\""
h6 file-then-bash "cat > s <<'EOF'
$DK $PS img:t
EOF
bash s"
# bash joins `data \` with the next line in an UNQUOTED body, so the first EOF is
# body text; read as the terminator, the apostrophe after it would swallow the push.
h6 unquoted-continued-body-then-push "cat <<EOF
data \\
EOF
it's
EOF
$DK $PS img:t"
# A shift read as a heredoc ends its "body" at the fi inside the string, and the
# closing quote then opens one that swallows the push.
h6 shift-then-multiline-string "x=\$((1<<fi))
echo \"
fi
\"; $DK $PS img:t"
# Green controls: a data body with quotes, and a shift, leave the code after them
# in sync.
sc h6ok a.sh "cat <<'EOF' >f
it's data; the push runs \"later\"
EOF
x=\$((1<<2))
scripts/$DK-$PS-retry.sh img:t"
expect sc-h6-data-body-quotes-ok 0 'bare 0' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-h6ok"
net1 h6pipe retry-helper "cat <<'EOF' >f
it's data
EOF
printf x | scripts/retry.sh -- cat"
expect wf-h6-data-body-then-pipe 1 'a pipe feeds a helper' --workflows "$TMP/h6pipe" --makefile "$GOODMK"

# --- round 6 L3/L4: a ) after an escaped backslash closes; nested quotes in values
net1 l3 none "T=\$(scripts/retry.sh -- echo \\\\) $DK $PS img:t"
expect wf-escaped-backslash-closes-subst 1 "$BS" --workflows "$TMP/l3" --makefile "$GOODMK"
sc l3 a.sh "T=\$(scripts/retry.sh -- echo \\\\) $DK $PS img:t"
expect sc-escaped-backslash-closes-subst 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-l3"
net1 l3ok retry-helper "T=\$(scripts/retry.sh -- echo \\) $DK $PS img:t)"
expect wf-escaped-paren-does-not-close 0 '0 bare network command(s)' --workflows "$TMP/l3ok" --makefile "$GOODMK"
sc l4 a.sh "T=\"\$(scripts/retry.sh -- echo \")\")\" $DK $PS img:t"
expect sc-nested-quote-in-assignment 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-l4"
net1 l4 none "T=\"\$(scripts/retry.sh -- echo \")\")\" $DK $PS img:t"
expect wf-nested-quote-in-assignment 1 "$BS" --workflows "$TMP/l4" --makefile "$GOODMK"

# --- round 7 F1: a helper inside a DATA heredoc body proves nothing ---------------
# (b), the helper count and the Trivy prefetch (c) read only code segments; a body
# that `cat` prints is data. (No Makefile twin: a recipe is one logical line, so a
# heredoc there never has a terminated body.)
wf f1 "$(head_)
      - name: Install trivy
        $NM retry-helper
        run: scripts/install-tool.sh trivy v0.77.0
      - name: Prefetch in a data body
        $NM retry-helper
        run: |
          cat <<EOF
          scripts/retry.sh -- trivy image --download-db-only
          EOF
$TRIVY_VULN"
expect wf-f1-prefetch-in-data-body 1 'no earlier DB prefetch' --workflows "$TMP/f1" --makefile "$GOODMK"
expect wf-f1-retry-helper-in-data-body 1 'marked retry-helper but calls none' --workflows "$TMP/f1" --makefile "$GOODMK"
net1 f1count none "cat <<'EOF'
scripts/retry.sh -- true
EOF"
expect wf-f1-data-body-helper-not-counted 0 ', 0 helper command(s)' --workflows "$TMP/f1count" --makefile "$GOODMK"
# Green control: a body fed to a shell is code, and its helper counts.
net1 f1fed retry-helper "bash <<'EOF'
scripts/retry.sh -- true
EOF"
expect wf-f1-shell-fed-body-helper-counts 0 'retry-helper calls verified 1 of 1' --workflows "$TMP/f1fed" --makefile "$GOODMK"

# --- round 7 F2: every body ends at its terminator; each probe hid a bare push ----
h7() {
  i=$((i + 1))
  sc "h7-$i" a.sh "$2"
  expect "sc-h7-$1" 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-h7-$i"
  net1 "h7-$i" none "$2"
  expect "wf-h7-$1" 1 "$BS" --workflows "$TMP/h7-$i" --makefile "$GOODMK"
}
i=0
h7 shell-word-in-comment "cat <<EOF # write this for sh later
it's
EOF
$DK $PS x"
h7 shell-fed-body-bounded "sh <<'EOF'
echo it's
EOF
$DK $PS x"
h7 delimiter-quote-inside "cat <<E\"O\"F
it's
EOF
$DK $PS x"
h7 delimiter-quote-leading "cat <<\"E\"OF
it's
EOF
$DK $PS x"
h7 delimiter-dollar "cat <<\$EOF
it's
\$EOF
$DK $PS x"
h7 delimiter-ansi-c "cat <<\$'EOF'
it's
EOF
$DK $PS x"
h7 delimiter-backslash-inside "cat <<E\\OF
it's
EOF
$DK $PS x"
# A shell word in the comment after the delimiter does not make the body code: its
# helper still proves nothing (the push after it is seen either way, bounded).
net1 h7comment retry-helper "cat <<'EOF' # for sh later
scripts/retry.sh -- true
EOF"
expect wf-h7-comment-shell-word-body-is-data 1 'marked retry-helper but calls none' --workflows "$TMP/h7comment" --makefile "$GOODMK"
# Green control: a mixed-quote delimiter's body ends at EOF, and the helper after
# it is code.
sc h7ok a.sh "cat <<E\"O\"F
it's
EOF
scripts/$DK-$PS-retry.sh img:t"
expect sc-h7-mixed-delimiter-then-helper-ok 0 'bare 0' --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-h7ok"

# --- round 5 Q7: nohup and stdbuf are command prefixes in the strict model --------
i=0
while IFS='|' read -r label cmd; do
  i=$((i + 1))
  sc "q7-$i" a.sh "$cmd"
  expect "sc-prefix-$label" 1 "$SCBAD" --workflows "$TMP/good" --makefile "$GOODMK" --scripts "$TMP/sc-q7-$i"
done <<PREFIX
nohup|nohup $DK $PS y
stdbuf-attached|stdbuf -oL $DK $PS y
stdbuf-separate|stdbuf -o L -e 0 $DK $PS y
stdbuf-long|stdbuf --output=L $DK $PS y
PREFIX

# --- S9: relative arguments are the CALLER's paths ---------------------------------
mkdir -p "$TMP/rel/wf"; cp "$TMP/good/ci.yml" "$TMP/rel/wf/ci.yml"; cp "$GOODMK" "$TMP/rel/g.mk"; cp -r "$TMP/sc-helper" "$TMP/rel/sc"
n=$((n + 1)); rc=0; out="$(cd "$TMP/rel" && "$CHECK" --workflows wf --makefile g.mk --scripts sc 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -qF 'steps marked 4 of 4 in 1 file(s)' <<<"$out" && grep -qF 'scripts scanned 1 of 1' <<<"$out"; then echo "ok    relative-args-from-caller-cwd (rc $rc)"
else echo "WRONG relative-args-from-caller-cwd: rc $rc:"; printf '%s\n' "$out" | sed 's/^/      /'; wrong=$((wrong + 1)); fi

# Corpus starvation: empty inputs fail closed, with a reason.
mkdir -p "$TMP/nowf"
expect starve-no-workflow-files 1 'no workflow files to check' --workflows "$TMP/nowf" --makefile "$GOODMK"
mkdir -p "$TMP/emptywf"; : >"$TMP/emptywf/ci.yml"; : >"$TMP/emptywf/other.yaml"
expect starve-empty-workflows 1 '0 run/uses steps in 2 workflow file(s)' --workflows "$TMP/emptywf" --makefile "$GOODMK"
: >"$TMP/empty.mk"
expect starve-empty-makefile 1 '0 recipe lines' --workflows "$TMP/good" --makefile "$TMP/empty.mk"
expect usage 2 'usage:' --bogus

# The real tree, then copies of it with one protection removed each.
expect real-tree 0 'check-net-retry: PASS'
cp -r "$ROOT/.github/workflows" "$TMP/real-wf"
cp "$ROOT/Makefile" "$TMP/real.mk"
expect real-copy 0 'PASS' --workflows "$TMP/real-wf" --makefile "$TMP/real.mk"
sed -i "0,/@\.\/scripts\/$DK-$PS-retry\.sh /s//@$DK $PS /" "$TMP/real.mk"
expect real-wrapper-removed 1 "'$DK push/pull' at a command position" --workflows "$TMP/real-wf" --makefile "$TMP/real.mk"
cp "$ROOT/Makefile" "$TMP/real.mk"
cp -r "$ROOT/.github/workflows" "$TMP/wf-noskip"
sed -i '0,/^          skip-setup-trivy: true$/{/^          skip-setup-trivy: true$/d}' "$TMP/wf-noskip/build-images.yml"
expect real-skip-setup-removed 1 'trivy-action without skip-setup-trivy: true' --workflows "$TMP/wf-noskip" --makefile "$TMP/real.mk"
cp -r "$ROOT/.github/workflows" "$TMP/wf-nomark"
sed -i "0,/^        $NM retry-helper$/{/^        $NM retry-helper$/d}" "$TMP/wf-nomark/build-images.yml"
expect real-marker-removed 1 "no '# net: <class>' marker" --workflows "$TMP/wf-nomark" --makefile "$TMP/real.mk"
cp -r "$ROOT/.github/workflows" "$TMP/wf-nohelper"
# shellcheck disable=SC2016 # a literal $TRIVY_CLI_VERSION in the sed pattern
sed -i '0,/scripts\/install-tool\.sh trivy "\$TRIVY_CLI_VERSION"$/s//echo no-install/' "$TMP/wf-nohelper/main.yml"
expect real-helper-call-removed 1 'no earlier scripts/install-tool.sh trivy step' --workflows "$TMP/wf-nohelper" --makefile "$TMP/real.mk"
cp -r "$ROOT/.github/workflows" "$TMP/wf-bare"
sed -i "0,/=600 scripts\/publish-image\.sh --reuse-local/s//=600 $DK pull/" "$TMP/wf-bare/build-images.yml"
expect real-helper-dropped-from-command 1 "'$DK push/pull/login' not run by a helper" --workflows "$TMP/wf-bare" --makefile "$TMP/real.mk"
# Starve the real corpus in a throwaway copy: every workflow emptied.
cp -r "$ROOT/.github/workflows" "$TMP/wf-starved"
for f in "$TMP/wf-starved"/*; do : >"$f"; done
expect real-starved 1 '0 run/uses steps' --workflows "$TMP/wf-starved" --makefile "$TMP/real.mk"

echo "check-net-retry-test: $n case(s), $wrong wrong"
[ "$n" -gt 0 ] && [ "$wrong" -eq 0 ]
