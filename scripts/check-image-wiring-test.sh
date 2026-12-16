#!/usr/bin/env bash
# SC2016: the single-quoted ${X}/$X are literal Dockerfile text, on purpose.
# shellcheck disable=SC2016
# Offline RED/GREEN proof of the directive arm of scripts/check-image-wiring.sh:
#   - grammar: every parser-directive header form measured on BuildKit v0.35.2,
#     each with the gate verdict it must give (OK = skip effective, WARN = not
#     effective, BUILD-ERR = BuildKit refuses the Dockerfile);
#   - required-ness: which FROM/ARG shapes need the directive, plus fail-closed;
#   - file states (missing, directory, unreadable, empty) with no stderr leak;
#   - end to end on the real tree (rc 0) and on copied trees broken two ways (rc 1).
# Fixtures are written with printf into a mktemp dir, so BOM/CR/tab/NBSP bytes
# are exact. Each case prints ok/WRONG; any WRONG, or zero cases, exits 1.
#
# --measure (local only, not in make lint; needs docker buildx, and network for
# the `# syntax=` rows, which pull the dockerfile:1 frontend): builds every
# grammar fixture over `ARG BASE_IMAGE` / `FROM ${BASE_IMAGE}` with
# `docker buildx build --call=check,format=json --build-arg BASE_IMAGE=scratch`
# and compares the daemon's verdict with the recorded BuildKit column. Run it
# after a BuildKit bump; a mismatch means the table (and maybe the gate) moved.
# It then builds every non-ERROR required-ness fixture as written (no directive)
# and checks InvalidDefaultArgInFrom fires exactly on REQUIRED (bar OVER-REQUIRE).
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
CHECK="$ROOT/scripts/check-image-wiring.sh"
MODE="${1:-}"
case "$MODE" in ''|--measure) ;; *) echo "usage: $0 [--measure]" >&2; exit 2 ;; esac
TMP="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP" 2>/dev/null || true; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/g" "$TMP/r"

# Fixture repos are throwaway: a caller's GIT_DIR/GIT_WORK_TREE made `git init` rewrite core.worktree in
# the caller's SHARED .git/config (measured incident). Every fixture git call goes through nogit_env;
# the real-tree reads (ls-files over $ROOT) keep the caller's repo on purpose.
nogit_env() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE "$@"; }

X=InvalidDefaultArgInFrom
BODY='ARG BASE_IMAGE\nFROM ${BASE_IMAGE}\n'
G_NAMES=() G_GATE=() G_BK=()
# g NAME GATE BUILDKIT HEADER_PRINTF_FORMAT
# GATE is what the gate must say; BUILDKIT is the measured daemon verdict. They
# differ only on a documented false RED (marked FALSE-RED in NAME).
g() {
  G_NAMES+=("$1"); G_GATE+=("$2"); G_BK+=("$3")
  # shellcheck disable=SC2059  # the format IS the fixture: escapes must expand
  printf "$4$BODY" > "$TMP/g/$1"
}
g plain                 OK  OK  "# check=skip=$X\n"
g key-upper             OK  OK  "# CHECK=skip=$X\n"
g key-title             OK  OK  "# Check=skip=$X\n"
g no-space-after-hash   OK  OK  "#check=skip=$X\n"
g tab-after-hash        OK  OK  "#\tcheck=skip=$X\n"
g spaces-after-hash     OK  OK  "#     check=skip=$X\n"
g nbsp-FALSE-RED        WARN OK "#\xc2\xa0check=skip=$X\n"
g indented-hash         WARN WARN "  # check=skip=$X\n"
g spaced-outer-eq       OK  OK  "# check = skip=$X\n"
g tab-outer-eq          OK  OK  "# check\t=skip=$X\n"
g vt-outer-eq           WARN WARN "# check\v=skip=$X\n"
g spaced-inner-eq       BUILD-ERR BUILD-ERR "# check=skip = $X\n"
g one-bom               OK  OK  "\xef\xbb\xbf# check=skip=$X\n"
g two-boms              BUILD-ERR BUILD-ERR "\xef\xbb\xbf\xef\xbb\xbf# check=skip=$X\n"
g bom-space-hash        WARN WARN "\xef\xbb\xbf # check=skip=$X\n"
g crlf                  OK  OK  "# check=skip=$X\r\n"
g trailing-spaces       OK  OK  "# check=skip=$X   \n"
g trailing-tab          OK  OK  "# check=skip=$X\t\n"
g crlf-trailing-space   OK  OK  "# check=skip=$X \r\n"
g skip-all              OK  OK  "# check=skip=all\n"
g skip-ALL              WARN WARN "# check=skip=ALL\n"
g skip-foo-all          WARN WARN "# check=skip=Foo,all\n"
g skip-lowercase        WARN WARN "# check=skip=invaliddefaultarginfrom\n"
g skip-foo-x            OK  OK  "# check=skip=Foo,$X\n"
g skip-trailing-comma   OK  OK  "# check=skip=$X,\n"
g skip-leading-comma    OK  OK  "# check=skip=,$X\n"
g skip-comma-tab        OK  OK  "# check=skip=Foo,\t$X\n"
g skip-comma-space      WARN WARN "# check=skip=Foo, $X\n"
g trailing-comment      OK  OK  "# check=skip=$X # why\n"
g skip-then-error       OK  OK  "# check=skip=$X;error=true\n"
g error-then-skip       OK  OK  "# check=error=true;skip=$X\n"
g error-space-skip      BUILD-ERR BUILD-ERR "# check=error=true; skip=$X\n"
g key-SKIP              BUILD-ERR BUILD-ERR "# check=SKIP=$X\n"
g skip-x-then-foo       WARN WARN "# check=skip=$X;skip=Foo\n"
g skip-foo-then-x       OK  OK  "# check=skip=Foo;skip=$X\n"
g four-parts            WARN WARN "# check=error=false;error=false;skip=Foo;skip=$X\n"
g part-without-eq       BUILD-ERR BUILD-ERR "# check=skip=Foo;$X\n"
g error-maybe           BUILD-ERR BUILD-ERR "# check=error=maybe;skip=$X\n"
g skip-empty            WARN WARN "# check=skip=\n"
g skip-quoted           WARN WARN "# check=skip=\"$X\"\n"
g two-check-lines       BUILD-ERR BUILD-ERR "# check=skip=$X\n# check=skip=$X\n"
g blank-first           WARN WARN "\n# check=skip=$X\n"
g comment-first         WARN WARN "# hello\n# check=skip=$X\n"
g unknown-key-first     WARN WARN "# foo=bar\n# check=skip=$X\n"
g syntax-first          OK  OK  "# syntax=docker/dockerfile:1\n# check=skip=$X\n"
g escape-first          OK  OK  "# escape=\\\\\n# check=skip=$X\n"
g ESCAPE-first          OK  OK  "# ESCAPE=\\\\\n# check=skip=$X\n"
g escape-backtick-first OK  OK  "# escape=\`\n# check=skip=$X\n"
g escape-invalid        BUILD-ERR BUILD-ERR "# escape=x\n# check=skip=$X\n"
g syntax-blank-check    WARN WARN "# syntax=docker/dockerfile:1\n\n# check=skip=$X\n"
g syntax-comment-check  WARN WARN "# syntax=docker/dockerfile:1\n# hello\n# check=skip=$X\n"
g shebang-first         OK  OK  "#!/usr/bin/env docker\n# check=skip=$X\n"
g two-escape-lines      BUILD-ERR BUILD-ERR "# escape=\\\\\n# escape=\\\\\n# check=skip=$X\n"
g escape-ESCAPE-lines   BUILD-ERR BUILD-ERR "# escape=\\\\\n# ESCAPE=\\\\\n# check=skip=$X\n"
g two-syntax-lines      BUILD-ERR BUILD-ERR "# syntax=docker/dockerfile:1\n# syntax=docker/dockerfile:1\n# check=skip=$X\n"
g check-key-CHECK-lines BUILD-ERR BUILD-ERR "# check=skip=$X\n# CHECK=skip=$X\n"
g skip-all-then-foo-FALSE-RED WARN OK "# check=skip=all;skip=Foo\n"
# Positive control for --measure: no directive at all must warn.
g no-directive          WARN WARN ""

# r NAME EXPECTED(REQUIRED|NOT-REQUIRED|ERROR) DOCKERFILE_PRINTF_FORMAT [MEASURE_BUILD_ARG]
# --measure builds each non-ERROR fixture as written (no directive) and expects
# InvalidDefaultArgInFrom to fire exactly when the gate says REQUIRED, except on
# a documented over-require (marked OVER-REQUIRE in NAME: the gate requires the
# directive, BuildKit does not fire; harmless). ERROR fixtures are fail-closed
# shapes the gate refuses to decide, so they have no BuildKit verdict to match.
# MEASURE_BUILD_ARG is passed to --measure only, where the fixture cannot build
# without it (an empty --platform is a build error, not a lint verdict).
R_NAMES=() R_WANT=() R_BARG=()
r() {
  R_NAMES+=("$1"); R_WANT+=("$2"); R_BARG+=("${4:-}")
  # shellcheck disable=SC2059
  printf "$3" > "$TMP/r/$1"
}
r arg-no-default        REQUIRED     'ARG X\nFROM ${X}\n'
r bare-dollar           REQUIRED     'FROM $X\n'
r arg-eq-empty          REQUIRED     'ARG X=\nFROM ${X}\n'
r arg-dq-empty          REQUIRED     'ARG X=""\nFROM ${X}\n'
r arg-sq-empty          REQUIRED     "ARG X=''\nFROM \${X}\n"
r undeclared            REQUIRED     'FROM ${X}\n'
r arg-after-first-from  REQUIRED     'ARG V=26.04\nFROM ubuntu:${V}\nARG X=ubuntu\nFROM ${X}\n'
r tag-no-default        REQUIRED     'ARG X\nFROM ubuntu:${X}\n'
r default-expansion-OVER-REQUIRE REQUIRED 'FROM ${X:-ubuntu}\n'
r default-of-undeclared REQUIRED     'ARG X=$Y\nFROM ${X}\n'
r braced-default-of-undeclared REQUIRED 'ARG X=${Y}\nFROM ${X}\n'
r tag-default-of-undeclared REQUIRED 'ARG V=$Y\nFROM ubuntu:${V}\n'
r default-of-empty      REQUIRED     'ARG Y\nARG X=$Y\nFROM ${X}\n'
r default-escaped-dollar REQUIRED    'ARG Y=ubuntu\nARG X=\\$Y\nFROM ${X}\n'
r default-sq-dollar     REQUIRED     "ARG Y=ubuntu\nARG X='\$Y'\nFROM \${X}\n"
r default-modifier-OVER-REQUIRE REQUIRED 'ARG X=${Y:-ubuntu}\nFROM ${X}\n'
r default-dq-fragment   REQUIRED     'ARG X=$Y""\nFROM ${X}\n'
r default-sq-fragment   REQUIRED     "ARG X=\$Y''\nFROM \${X}\n"
r braced-dq-fragment    REQUIRED     'ARG X=${Y}""\nFROM ${X}\n'
r inner-dq-fragment     REQUIRED     'ARG Y=x\nARG X=$Z"$W"\nFROM ${X}\n'
r lowercase-from        REQUIRED     'from $X\n'
r arg-unused            NOT-REQUIRED 'ARG X\nFROM ubuntu:26.04\n'
r platform-var          NOT-REQUIRED 'ARG P\nFROM --platform=${P} ubuntu:26.04\n' P=linux/amd64
r tag-with-default      NOT-REQUIRED 'ARG V=26.04\nFROM ubuntu:${V}\n'
r quoted-default        NOT-REQUIRED 'ARG X="ubuntu"\nFROM ${X}\n'
r multi-arg-line        NOT-REQUIRED 'ARG A=1 X=ubuntu\nFROM ${X}\n'
r default-of-global     NOT-REQUIRED 'ARG Y=ubuntu\nARG X=$Y\nFROM ${X}\n'
r default-of-global-same-line NOT-REQUIRED 'ARG Y=ubuntu X=$Y\nFROM ${X}\n'
r default-dq-expands    NOT-REQUIRED 'ARG Y=ubuntu\nARG X="$Y"\nFROM ${X}\n'
r default-prefix-undeclared NOT-REQUIRED 'ARG X=ubuntu$Y\nFROM ${X}\n'
r no-from               ERROR        'ARG X=1\nRUN true\n'
r from-continuation     ERROR        'FROM \\\n  ubuntu:26.04\n'
r from-backtick-continuation ERROR   '# escape=`\nARG X\nFROM `\n  ${X}\n'

pass=0 wrong=0
report() { # report OK? NAME DETAIL
  if [ "$1" = 1 ]; then pass=$((pass + 1)); printf 'ok    %-26s %s\n' "$2" "$3"
  else wrong=$((wrong + 1)); printf 'WRONG %-26s %s\n' "$2" "$3"; fi
}
# dcheck FILE -> sets OUT (first line, stdout), ERR (stderr), DRC
dcheck() {
  DRC=0
  OUT="$("$CHECK" --directive-check "$1" 2>"$TMP/stderr")" || DRC=$?
  ERR="$(cat "$TMP/stderr")"
}

if [ "$MODE" = --measure ]; then
  command -v docker >/dev/null || { echo "measure: docker not on PATH" >&2; exit 2; }
  mism=0
  printf '%-26s %-9s %-9s %-9s\n' FIXTURE GATE RECORDED MEASURED
  for i in "${!G_NAMES[@]}"; do
    n="${G_NAMES[$i]}"; ctx="$TMP/m/$n"; mkdir -p "$ctx"; cp "$TMP/g/$n" "$ctx/Dockerfile"
    mrc=0
    docker buildx build -q --call=check,format=json --build-arg BASE_IMAGE=scratch "$ctx" \
      >"$TMP/m.out" 2>"$TMP/m.err" </dev/null || mrc=$?
    if grep -q "\"ruleName\": *\"$X\"" "$TMP/m.out"; then got=WARN
    elif [ "$mrc" -ne 0 ] && grep -q '^ERROR' "$TMP/m.err"; then got=BUILD-ERR
    elif [ "$mrc" -eq 0 ]; then got=OK
    else got="UNKNOWN(rc=$mrc)"; fi
    mark=""; if [ "$got" != "${G_BK[$i]}" ]; then mark="  <-- MISMATCH"; mism=$((mism + 1)); fi
    printf '%-26s %-9s %-9s %-9s%s\n' "$n" "${G_GATE[$i]}" "${G_BK[$i]}" "$got" "$mark"
  done
  # Required-ness: each fixture as written (no directive; a build-arg only where
  # the row names one). Only
  # InvalidDefaultArgInFrom counts (UndefinedArgInFrom etc. may fire too).
  rn=0 rfire=0 rquiet=0
  printf '%-34s %-12s %-6s %-6s\n' FIXTURE GATE EXPECT MEASURED
  for i in "${!R_NAMES[@]}"; do
    n="${R_NAMES[$i]}"
    if [ "${R_WANT[$i]}" = ERROR ]; then
      printf '%-34s %-12s %s\n' "$n" ERROR "(not measured: fail-closed shape, the gate refuses to decide)"; continue
    fi
    ctx="$TMP/mr/$n"; mkdir -p "$ctx"; cp "$TMP/r/$n" "$ctx/Dockerfile"
    mrc=0; barg=()
    if [ -n "${R_BARG[$i]}" ]; then barg=(--build-arg "${R_BARG[$i]}"); fi
    # ${a[@]+...}: an empty "${a[@]}" is an unbound-variable error on bash < 4.4.
    docker buildx build -q --call=check,format=json ${barg[@]+"${barg[@]}"} "$ctx" \
      >"$TMP/m.out" 2>"$TMP/m.err" </dev/null || mrc=$?
    # rc 1 with no ERROR line is "other warnings found" (e.g. UndefinedArgInFrom):
    # the lint ran. An ERROR line without the rule means it may not have: UNKNOWN.
    if grep -q "\"ruleName\": *\"$X\"" "$TMP/m.out"; then got=FIRES
    elif [ "$mrc" -eq 0 ] || { [ "$mrc" -eq 1 ] && ! grep -q '^ERROR' "$TMP/m.err"; }; then got=QUIET
    else got="UNKNOWN(rc=$mrc)"; fi
    want=QUIET
    if [ "${R_WANT[$i]}" = REQUIRED ] && [[ $n != *OVER-REQUIRE* ]]; then want=FIRES; fi
    rn=$((rn + 1))
    case "$want" in FIRES) rfire=$((rfire + 1)) ;; *) rquiet=$((rquiet + 1)) ;; esac
    mark=""; if [ "$got" != "$want" ]; then mark="  <-- MISMATCH"; mism=$((mism + 1)); fi
    printf '%-34s %-12s %-6s %-6s%s\n' "$n" "${R_WANT[$i]}" "$want" "$got" "$mark"
  done
  echo "check-image-wiring-test --measure: ${#G_NAMES[@]} grammar + $rn required-ness fixture(s) ($rfire expected to fire, $rquiet quiet), $mism mismatch(es) ($(docker buildx inspect 2>/dev/null | grep -m1 'BuildKit version' || echo 'BuildKit version: unknown'))"
  # Both directions must be measured, or a dead oracle reads as agreement.
  if [ "${#G_NAMES[@]}" -gt 0 ] && [ "$rfire" -gt 0 ] && [ "$rquiet" -gt 0 ] && [ "$mism" -eq 0 ]; then exit 0; fi
  exit 1
fi

# Grammar: the satisfaction verdict, under a body that always requires it.
for i in "${!G_NAMES[@]}"; do
  n="${G_NAMES[$i]}"; dcheck "$TMP/g/$n"
  read -r req sat _ <<< "$OUT" || true
  ok=0; if [ "$DRC" -eq 0 ] && [ "$req" = REQUIRED ] && [ "${sat%:}" = "${G_GATE[$i]}" ] && [ -z "$ERR" ]; then ok=1; fi
  report "$ok" "g:$n" "want REQUIRED ${G_GATE[$i]}, got rc=$DRC '$OUT'${ERR:+ stderr='$ERR'}"
done

# Required-ness.
for i in "${!R_NAMES[@]}"; do
  n="${R_NAMES[$i]}"; dcheck "$TMP/r/$n"
  read -r req _ <<< "$OUT" || true
  if [ "${R_WANT[$i]}" = ERROR ]; then want_rc=2; else want_rc=0; fi
  ok=0; if [ "$DRC" -eq "$want_rc" ] && [ "$req" = "${R_WANT[$i]}" ] && [ -z "$ERR" ]; then ok=1; fi
  report "$ok" "r:$n" "want ${R_WANT[$i]} rc=$want_rc, got rc=$DRC '$OUT'${ERR:+ stderr='$ERR'}"
done

# File states: each must exit 2 with its own reason and nothing on stderr.
mkdir "$TMP/f"; mkdir "$TMP/f/dir"; : > "$TMP/f/empty"
printf '# check=skip=%s\nFROM ${X}\n' "$X" > "$TMP/f/unreadable"; chmod 000 "$TMP/f/unreadable"
fcase() { # NAME FILE REASON
  dcheck "$2"
  ok=0; if [ "$DRC" -eq 2 ] && [ "$OUT" = "ERROR $3" ] && [ -z "$ERR" ]; then ok=1; fi
  report "$ok" "f:$1" "want rc=2 'ERROR $3', got rc=$DRC '$OUT'${ERR:+ stderr='$ERR'}"
}
fcase missing   "$TMP/f/nope"  "missing or not a regular file"
fcase directory "$TMP/f/dir"   "missing or not a regular file"
fcase empty     "$TMP/f/empty" "is empty"
if [ -r "$TMP/f/unreadable" ]; then
  echo "skip  f:unreadable             (running as root: chmod 000 is still readable)"
else
  fcase unreadable "$TMP/f/unreadable" "not readable"
fi

# End to end: check-image-wiring.sh over the real tree, then over copies.
e2e() { # NAME TREE WANT_RC WANT_REGEX
  local erc=0 out
  if [ "$2" = "$ROOT" ]; then out="$("$CHECK" "$2" 2>&1)" || erc=$?
  else out="$(nogit_env "$CHECK" "$2" 2>&1)" || erc=$?; fi
  ok=0; if [ "$erc" -eq "$3" ] && grep -qE "$4" <<< "$out"; then ok=1; fi
  report "$ok" "e:$1" "want rc=$3 /$4/, got rc=$erc"
  [ "$ok" -eq 1 ] || printf '%s\n' "$out" | sed 's/^/      /'
}
copy_tree() { # DEST: the files check-image-wiring.sh reads, in a fresh git repo
  mkdir -p "$1"
  (cd "$ROOT" && git ls-files --cached --others --exclude-standard Makefile .github/workflows/main.yml .github/workflows/build-images.yml \
     '*/.mise.toml' '*/Dockerfile') | while IFS= read -r f; do
    mkdir -p "$1/$(dirname "$f")"; cp "$ROOT/$f" "$1/$f"
  done
  nogit_env git -C "$1" init -q
  [ -f "$1/go/Dockerfile" ] && [ -f "$1/base/Dockerfile" ] && [ -f "$1/Makefile" ] \
    || { echo "HARNESS: copy_tree did not copy the tree into $1"; exit 1; }
}
# copy_tree under a live redirect must leave the caller's shared config alone (positive control: it is live).
gx="$TMP/gx"; mkdir -p "$gx/copy"
# The redirect's work tree is a copy of the files copy_tree reads, and copy_tree runs with ROOT there
# (its ls-files follows the redirect: against the caller's ROOT it lists nothing and the case would
# exit on the harness guard, which the `|| true` below used to swallow).
(cd "$ROOT" && git ls-files --cached --others --exclude-standard Makefile .github/workflows/main.yml .github/workflows/build-images.yml \
   '*/.mise.toml' '*/Dockerfile') | while IFS= read -r f; do
  mkdir -p "$gx/copy/$(dirname "$f")"; cp "$ROOT/$f" "$gx/copy/$f"
done
nogit_env git -C "$gx" init -q main && nogit_env git -C "$gx/main" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m t \
  && nogit_env git -C "$gx/main" worktree add -q "$gx/wt" -b gx-wt
gx_gd="$gx/main/.git/worktrees/wt"
gx_live="$(GIT_DIR="$gx_gd" GIT_WORK_TREE="$gx/copy" git rev-parse --git-dir 2>&1)"
( export GIT_DIR="$gx_gd" GIT_WORK_TREE="$gx/copy" ROOT="$gx/copy"; copy_tree "$gx/fx" ) >"$gx/fx.log" 2>&1 || true
gx_wt="$(git config --file "$gx/main/.git/config" --get core.worktree 2>&1 || true)"
ok=0; if [ "$gx_live" = "$gx_gd" ] && [ -d "$gx/fx/.git" ] && [ -f "$gx/fx/Makefile" ] && [ -z "$gx_wt" ]; then ok=1; fi
report "$ok" "git-env-immune" "want live redirect, a fixture repo at gx/fx and no core.worktree in the shared config, got live=[$gx_live] core.worktree=[$gx_wt] copy_tree said: $(head -c 300 "$gx/fx.log")"
e2e real-tree "$ROOT" 0 '^check-image-wiring: PASS$'
copy_tree "$TMP/blank"
{ printf '\n'; cat "$ROOT/go/Dockerfile"; } > "$TMP/blank/go/Dockerfile"
grep -qx "# check=skip=$X" "$TMP/blank/go/Dockerfile" || { echo "HARNESS: blank-line mutation lost the directive"; exit 1; }
e2e blank-before-directive "$TMP/blank" 1 '^FAIL go: go/Dockerfile: directive not effective'
copy_tree "$TMP/base"
sed 's/^ARG UBUNTU_VERSION=.*/ARG UBUNTU_VERSION=""/' "$ROOT/base/Dockerfile" > "$TMP/base/base/Dockerfile"
grep -qx 'ARG UBUNTU_VERSION=""' "$TMP/base/base/Dockerfile" || { echo "HARNESS: base mutation did not land"; exit 1; }
e2e base-empty-default "$TMP/base" 1 '^FAIL base: base/Dockerfile: directive not effective.*UBUNTU_VERSION'

total=$((pass + wrong))
echo "check-image-wiring-test: $pass/$total ok"
[ "$total" -gt 0 ] || { echo "check-image-wiring-test: ERROR: ran 0 cases"; exit 1; }
[ "$wrong" -eq 0 ]
