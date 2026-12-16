#!/usr/bin/env bash
# Every image build context (a directory holding a .mise.toml manifest) must be
# wired into the places that are still hand-edited per image (see the
# "Per-image registry" backlog item in CLAUDE.md). Adding the dotnet image missed
# half of them on the first pass; this gate makes a missing one fail `make lint`.
#
# For each DIR/.mise.toml (tracked or new, not gitignored):
#   - Makefile has a `smoke-DIR:` target, and `ci:` lists it;
#   - .github/workflows/build-images.yml (the reusable workflow holding the build
#     steps) has a NON-comment `make smoke-image` line for the image
#     docker-ubuntu-DIR whose MANIFESTS include DIR/.mise.toml;
#   - the `images:` block of main.yml's paths filter lists `DIR/**` (other filter
#     outputs, e.g. `dotnet:`, do not count: build/static-check key on `images`).
#   - DIR/Dockerfile (every DIR, base included) carries a BuildKit `check` parser
#     directive skipping InvalidDefaultArgInFrom in its LEADING PARSER-DIRECTIVE
#     BLOCK whenever the directive is REQUIRED, and never one BuildKit refuses.
# Each wiring arm matches the specific structure, not the text anywhere in the
# file: an unrelated mention (a comment, another filter, base/.mise.toml on every
# smoke line) must not satisfy it.
#
# The directive arm (directive_* below) models what BuildKit v0.35.2 honours,
# measured on that daemon (scripts/check-image-wiring-test.sh --measure re-derives
# the table after a BuildKit bump):
#   REQUIRED when any FROM image token (first word after FROM not starting `--`)
#   references a variable ($X or ${X...}) that is not a global ARG (declared
#   before the first FROM) with a non-empty default; `ARG X`, `X=`, `X=""`,
#   `X=''`, stage-local and undeclared all count as empty. A default is resolved
#   by ONE pass of `$NAME`/`${NAME}` against the earlier global defaults
#   (`ARG Y=ubuntu` + `ARG X=$Y` is non-empty; `ARG X=$Y` with Y undeclared or
#   empty is empty); a default it cannot model (single-quoted `$`, the escape
#   character, a quote fragment such as `$Y""` or `$Z"$W"` -- any quote left
#   once a whole-value "..."/'...' wrap is stripped -- or a `$` left after the
#   pass) counts as empty. `${X:-dflt}` in a FROM
#   or a default is over-required (harmless). Fails closed (exit 2 / a FAIL line)
#   on a FROM line ending in the escape character (`\`, or a backtick under an
#   escape directive) and on a Dockerfile with no FROM.
#   SATISFIED when, after one leading UTF-8 BOM (a second is a build error) and
#   an optional `#!` line 1, the run of `#KEY=VALUE` lines starting at column 0
#   (key syntax|escape|check, any case, only space/tab before its `=`; it ends at
#   the first blank, indented, non-matching or other-key line) repeats no key
#   (a build error, measured for all three) and holds a `check` whose value, cut at its first space and split on `;` (at most 3 parts), has
#   only skip/experimental/error keys (else build error; `error` must parse as a
#   Go bool) and whose LAST `skip` is exactly `all` or lists
#   InvalidDefaultArgInFrom (case-sensitive, comma-separated, entries trimmed).
#   An `escape` value other than `\` or a backtick is a build error. A directive
#   BuildKit would refuse fails even where it is not required.
# Known gaps (the gate is blind or stricter than BuildKit here):
#   - a non-empty but INVALID default (e.g. an uppercase registry) also fires
#     InvalidDefaultArgInFrom; the gate treats it as satisfying, so it misses it;
#   - a `BUILDKIT_DOCKERFILE_CHECK` build-arg overrides the directive entirely;
#     this repo passes none, and with one the gate would go blind;
#   - `skip=all;skip=Foo` is honoured by BuildKit (a skip=all sticks) but FAILS
#     here (last skip wins): a false RED, the safe direction;
#   - whitespace after `#` is ASCII only (LC_ALL=C): `#`+NBSP+`check=...` is
#     honoured by BuildKit but FAILS here (a false RED, the safe direction);
#   - a block that is a build error before its `escape` line (a second BOM, a
#     repeated key) leaves the escape character at `\`; the file FAILs anyway.
# Usage: scripts/check-image-wiring.sh [REPO_ROOT]   (default: the repo of this script)
#        scripts/check-image-wiring.sh --directive-check FILE
#          prints `REQUIRED|NOT-REQUIRED OK|WARN|BUILD-ERR[: reason]` (exit 0), or
#          `ERROR reason` (exit 2) when it cannot decide; used by the test.
set -euo pipefail
export LC_ALL=C

_trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

# _resolve_default VAL: prints a global ARG default after ONE pass of $NAME /
# ${NAME} substitution against the earlier global defaults in gdef (the caller's,
# already resolved; undeclared = empty). Prints "" (= required) for anything the
# pass cannot model: a single-quoted `$`, the escape character DESC (`\$`),
# a quote fragment (any quote left once a whole-value wrap is stripped), or a
# `$` left over (`${Y:-x}`, `$1`, `$$`).
_resolve_default() {
  local v="$1" out="" n
  # shellcheck disable=SC2016  # a literal regex: \$ and \{ are pattern text
  local re_ref='^([^$]*)\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))'
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}"; [[ $v != *'$'* ]] || v="" ; printf '%s' "$v"; return 0 ;;
  esac
  [[ $v != *"$DESC"* ]] || return 0
  # A quote left after the wrap-strip is a fragment BuildKit removes (`$Y""`,
  # `$Z"$W"`): counted as literal text it made an empty default non-empty.
  [[ $v != *[\"\']* ]] || return 0
  while [[ $v == *'$'* ]]; do
    [[ $v =~ $re_ref ]] || return 0
    n="${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
    out="$out${BASH_REMATCH[1]}${gdef[$n]:-}"
    v="${v:${#BASH_REMATCH[0]}}"
  done
  printf '%s' "$out$v"
}

# directive_required: reads L (the file's lines) and DESC (the escape character
# directive_satisfied found); sets DREQ/DWHY. Returns 1 with DMSG set when it
# cannot decide (fail closed).
directive_required() {
  local -A gdef=()
  local re_arg="^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)(=(\"[^\"]*\"|'[^']*'|[^[:space:]]*))?"
  local re_var='\$\{?([A-Za-z_][A-Za-z0-9_]*)'
  local i line w rest name val img tok nfrom=0
  local -a ws=()
  DREQ=NOT-REQUIRED; DWHY=""
  for i in "${!L[@]}"; do
    line="${L[$i]%$'\r'}"
    if [ "$i" -eq 0 ]; then line="${line#$'\xef\xbb\xbf'}"; fi
    w=""; rest=""
    read -r w rest <<< "$line" || true
    case "${w,,}" in
      arg)
        [ "$nfrom" -eq 0 ] || continue
        while [[ $rest =~ $re_arg ]]; do
          name="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[3]}"
          gdef[$name]="$(_resolve_default "$val")"
          rest="${rest:${#BASH_REMATCH[0]}}"
        done ;;
      from)
        nfrom=$((nfrom + 1))
        tok="$(_trim "$line")"
        if [[ $tok == *"$DESC" ]]; then
          DMSG="line $((i + 1)): FROM ends in a $DESC continuation (not parsed; fail closed)"; return 1
        fi
        img=""
        read -r -a ws <<< "$rest" || true
        for tok in "${ws[@]}"; do
          case "$tok" in --*) continue ;; esac
          img="$tok"; break
        done
        if [ -z "$img" ]; then DMSG="line $((i + 1)): FROM has no image (fail closed)"; return 1; fi
        tok="$img"
        while [[ $tok =~ $re_var ]]; do
          name="${BASH_REMATCH[1]}"
          if [ -z "${gdef[$name]:-}" ] && [ "$DREQ" = NOT-REQUIRED ]; then
            DREQ=REQUIRED; DWHY="line $((i + 1)): FROM uses \$$name, not a global ARG with a non-empty default"
          fi
          tok="${tok#*"${BASH_REMATCH[0]}"}"
        done ;;
    esac
  done
  if [ "$nfrom" -eq 0 ]; then DMSG="has no FROM line (fail closed)"; return 1; fi
  return 0
}

# directive_satisfied: reads L; sets DSAT (OK|WARN|BUILD-ERR), DMSG and DESC
# (the effective escape character: `\`, or a backtick set by an escape directive).
directive_satisfied() {
  local bom=$'\xef\xbb\xbf' X=InvalidDefaultArgInFrom
  # Key/`=` gap: space or tab only (BuildKit treats `check<VT>=` as no directive).
  local re_dir='^([a-zA-Z][a-zA-Z0-9]*)[ '$'\t'']*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$'
  local n=${#L[@]} i=0 line l0 k v p cval="" cline=0 nchk=0 r c have_skip=0 skip="" e seen=" "
  local -a parts=() ents=()
  l0="${L[0]#"$bom"}"
  if [[ $l0 == "$bom"* ]]; then DSAT=BUILD-ERR; DMSG="more than one leading UTF-8 BOM"; return 0; fi
  if [[ $l0 == '#!'* ]]; then i=1; fi
  while [ "$i" -lt "$n" ]; do
    if [ "$i" -eq 0 ]; then line="$l0"; else line="${L[$i]}"; fi
    line="${line%$'\r'}"
    [[ $line == '#'* ]] || break
    line="${line#\#}"; line="${line#"${line%%[![:space:]]*}"}"
    [[ $line =~ $re_dir ]] || break
    k="${BASH_REMATCH[1],,}"
    case "$k" in syntax|escape|check) ;; *) break ;; esac
    # A repeated key (any case) is a build error for all three keys (measured).
    if [[ $seen == *" $k "* ]]; then
      DSAT=BUILD-ERR; DMSG="line $((i + 1)): only one $k parser directive can be used"; return 0
    fi
    seen="$seen$k "
    if [ "$k" = escape ]; then
      case "${BASH_REMATCH[2]}" in
        "\\"|'`') DESC="${BASH_REMATCH[2]}" ;;
        *) DSAT=BUILD-ERR; DMSG="line $((i + 1)): invalid escape token '${BASH_REMATCH[2]}' (only \ or \`)"; return 0 ;;
      esac
    fi
    if [ "$k" = check ]; then nchk=1; cval="${BASH_REMATCH[2]}"; cline=$((i + 1)); fi
    i=$((i + 1))
  done
  if [ "$nchk" -eq 0 ]; then
    DSAT=WARN; DMSG="no check directive in the leading parser-directive block"; return 0
  fi
  r="$(_trim "${cval%% *}")"; c=0
  while [ "$c" -lt 2 ] && [[ $r == *';'* ]]; do parts+=("${r%%;*}"); r="${r#*;}"; c=$((c + 1)); done
  parts+=("$r")
  for p in "${parts[@]}"; do
    if [[ $p != *=* ]]; then DSAT=BUILD-ERR; DMSG="line $cline: invalid check option '$p'"; return 0; fi
    k="$(_trim "${p%%=*}")"; v="${p#*=}"
    case "$k" in
      skip) have_skip=1; skip="$v" ;;
      experimental) ;;
      error)
        case "$(_trim "$v")" in
          1|t|T|TRUE|true|True|0|f|F|FALSE|false|False) ;;
          *) DSAT=BUILD-ERR; DMSG="line $cline: check error value '$v' is not a boolean"; return 0 ;;
        esac ;;
      *) DSAT=BUILD-ERR; DMSG="line $cline: unknown check option '$k'"; return 0 ;;
    esac
  done
  DSAT=WARN; DMSG="line $cline: check directive does not skip $X"
  [ "$have_skip" -eq 1 ] || return 0
  if [ "$skip" = all ]; then DSAT=OK; DMSG=""; return 0; fi
  IFS=, read -r -a ents <<< "$skip" || true
  for e in "${ents[@]}"; do
    if [ "$(_trim "$e")" = "$X" ]; then DSAT=OK; DMSG=""; return 0; fi
  done
  return 0
}

# directive_eval FILE: sets DREQ, DWHY, DSAT, DMSG. Returns 2 (DMSG = reason)
# when it cannot decide.
directive_eval() {
  local f="$1"
  DREQ=""; DWHY=""; DSAT=""; DMSG=""; DESC="\\"
  if [ ! -f "$f" ]; then DMSG="missing or not a regular file"; return 2; fi
  if [ ! -r "$f" ]; then DMSG="not readable"; return 2; fi
  if [ ! -s "$f" ]; then DMSG="is empty"; return 2; fi
  L=()
  mapfile -t L < "$f" 2>/dev/null || { DMSG="not readable"; return 2; }
  # satisfied first: it reads the escape directive that required-ness needs.
  directive_satisfied
  local sat="$DSAT" msg="$DMSG"
  directive_required || return 2
  DSAT="$sat"; DMSG="$msg"
  return 0
}

if [ "${1:-}" = --directive-check ]; then
  [ "$#" -eq 2 ] || { echo "usage: $0 --directive-check FILE" >&2; exit 2; }
  drc=0; directive_eval "$2" || drc=$?
  if [ "$drc" -ne 0 ]; then echo "ERROR $DMSG"; exit 2; fi
  echo "$DREQ $DSAT${DMSG:+: $DMSG}"
  exit 0
fi

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
mk="$root/Makefile"
wf="$root/.github/workflows/main.yml"
bw="$root/.github/workflows/build-images.yml"
[ -f "$mk" ] && [ -f "$wf" ] || { echo "check-image-wiring: ERROR: Makefile or main.yml missing under $root" >&2; exit 2; }
# Fail closed: without the file that holds the smoke steps nothing can be checked.
[ -f "$bw" ] || { echo "check-image-wiring: ERROR: $bw missing (the smoke-image steps live there)" >&2; exit 2; }

# --others --exclude-standard: a brand-new image dir is checked before its first commit.
dirs="$(git -C "$root" ls-files --cached --others --exclude-standard '*/.mise.toml' \
  | sed -n 's#^\([^/]*\)/\.mise\.toml$#\1#p' | sort -u)"
n=0; vn=0; bad=0
while IFS= read -r d; do
  [ -n "$d" ] || continue
  n=$((n+1))
  grep -qE "^smoke-${d}:" "$mk" || { echo "FAIL $d: no smoke-${d} target in Makefile"; bad=$((bad+1)); }
  ci_line="$(grep -E '^ci:' "$mk" || true)"
  grep -qE "[[:space:]]smoke-${d}([[:space:]]|$)" <<< "$ci_line" \
    || { echo "FAIL $d: Makefile ci: does not run smoke-${d}"; bad=$((bad+1)); }
  smoke_lines="$(grep -vE '^[[:space:]]*#' "$bw" | grep -E 'make smoke-image ' \
    | grep -F "docker-ubuntu-${d}:" | grep -F "${d}/.mise.toml" || true)"
  [ -n "$smoke_lines" ] \
    || { echo "FAIL $d: build-images.yml has no smoke-image step for docker-ubuntu-${d} with ${d}/.mise.toml"; bad=$((bad+1)); }
  images_block="$(awk '/^[[:space:]]*images:[[:space:]]*$/{f=1;next} f&&/^[[:space:]]*[A-Za-z_-]+:[[:space:]]*$/{f=0} f' "$wf")"
  grep -qE "^[[:space:]]*- '${d}/\*\*'" <<< "$images_block" \
    || { echo "FAIL $d: main.yml paths filter 'images:' lacks '${d}/**'"; bad=$((bad+1)); }
  # Directive arm: every image dir, base included (see the header).
  drc=0; directive_eval "$root/$d/Dockerfile" || drc=$?
  if [ "$drc" -ne 0 ]; then
    echo "FAIL $d: $d/Dockerfile $DMSG"; bad=$((bad+1))
  elif [ "$DSAT" = BUILD-ERR ]; then
    echo "FAIL $d: $d/Dockerfile: BuildKit would refuse to build: $DMSG"; bad=$((bad+1))
  elif [ "$DREQ" = REQUIRED ]; then
    vn=$((vn+1))
    if [ "$DSAT" = OK ]; then
      echo "directive $d: required ($DWHY); skip effective"
    else
      echo "FAIL $d: $d/Dockerfile: directive not effective: $DMSG ($DWHY)"; bad=$((bad+1))
    fi
  else
    echo "directive $d: not required (every FROM variable has a non-empty global ARG default)"
  fi
done <<< "$dirs"
[ "$n" -gt 0 ] || { echo "check-image-wiring: ERROR: found no */.mise.toml image dirs" >&2; exit 2; }
grep -qE '^[[:space:]]*images:[[:space:]]*$' "$wf" || { echo "check-image-wiring: ERROR: no 'images:' paths-filter block in $wf" >&2; exit 2; }
echo "check-image-wiring: checked $n image dir(s): $(tr '\n' ' ' <<< "$dirs")"
echo "check-image-wiring: checked $n Dockerfile(s), $vn need the directive"
if [ "$bad" -ne 0 ]; then echo "check-image-wiring: FAIL ($bad missing)"; exit 1; fi
echo "check-image-wiring: PASS"
