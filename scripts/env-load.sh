#!/usr/bin/env bash
# env-load.sh FILE KEY:CLASS... — validate a .env file as DATA and print its values.
#
# The Makefile never includes .env as make code (a make line can set a
# target-specific variable, an `export`, a pattern rule, ... that no `$(origin)`
# guard sees). It runs this loader instead and decodes its output.
#
# KEY:CLASS names every key the caller knows about (the Makefile's ENV_SPEC is the
# single source). A value class (uint user login one goprivate text) allows the key
# and constrains its value; a refusal class (secret shell cmdline) names a key that
# is never accepted from a file, with the reason. Any other key is refused.
#
# Grammar, per line: blank; `#` comment; KEY=VALUE, KEY="VALUE", KEY='VALUE'.
#   unquoted: no leading/trailing whitespace, no # $ ` \ " '
#   "...":    no " \ $ `
#   '...':    no '
# Refused: control characters (one trailing CR is stripped), NUL, a UTF-8 BOM, a
# duplicate key, an `export ` prefix, spaces around `=`. A missing final newline is
# accepted. EVERY line is validated before anything is printed, so a bad line
# anywhere yields no output at all (no partial assignment).
#
# Output (stdout): KEY<0x1f>VALUE<0x1e> per assignment. Errors (stderr):
# `<file>:<line>: <why>`, exit 1. A missing FILE prints nothing, exit 0.
#
# Needs bash >= 4 (associative arrays); checked first, so bash 3.2 (macOS /bin/bash)
# gets a clear message on stderr, which make's $(shell) passes through to the user.
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    printf 'env-load.sh needs bash >= 4 (found %s)\n' "${BASH_VERSION:-a shell that is not bash}" >&2
    exit 1
fi
set -euo pipefail
export LC_ALL=C

f="${1:?usage: env-load.sh FILE KEY:CLASS...}"
shift
name="${f##*/}"

die() { printf '%s\n' "$name:$1" >&2; exit 1; }

declare -A class=()
allowed=""
for s in "$@"; do
    k="${s%%:*}" c="${s#*:}"
    case "$c" in
        uint|user|login|one|goprivate|text) allowed+="${allowed:+ }$k" ;;
        secret|shell|cmdline) ;;
        *) printf 'env-load.sh: bad spec %s\n' "$s" >&2; exit 2 ;;
    esac
    class[$k]="$c"
done

[ -e "$f" ] || [ -L "$f" ] || exit 0
[ -f "$f" ] || die " not a regular file"
[ -r "$f" ] || die " not readable"
# bash `read` silently drops NUL bytes, so look for them first.
if [ "$(tr -d '\000' < "$f" | wc -c)" -ne "$(wc -c < "$f")" ]; then
    die " contains a NUL byte"
fi

re_key='^[A-Za-z_][A-Za-z0-9_]*$'
re_assign='^([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
re_bundler='^[A-Za-z_][A-Za-z0-9_]*( +=|= +)'
re_export='^[[:space:]]*export[[:space:]]'
re_blank='^ *$'
re_comment='^ *#'
re_ctrl='[[:cntrl:]]'
re_dq='^"([^"\\$`]*)"$'
re_sq="^'([^']*)'\$"
re_unq_bad="[#\$\`\\\\\"']"
re_ends_ws='(^[[:space:]]|[[:space:]]$)'
declare -A re_class=(
    [uint]='^[0-9]+$'
    [user]='^[a-z_][a-z0-9_-]{0,31}$'
    [login]='^([A-Za-z0-9-]{1,39})?$'
    [one]='^(1|)$'
    [goprivate]='^[A-Za-z0-9.,/_*?-]*$'
    [text]='^[^[:cntrl:]]*$'
)
declare -A why_class=(
    [uint]='a number'
    [user]='a Linux user name: [a-z_][a-z0-9_-], at most 32 characters'
    [login]='a GitHub login: letters, digits and -, at most 39, or empty'
    [one]='exactly 1, or empty'
    [goprivate]='comma-separated module path prefixes: letters, digits and . , / _ * ? -'
    [text]='printable text'
)
declare -A refusal=(
    [secret]='a secret: export it in your shell only, never in a file'
    [shell]='set it only in your shell (export) or on the make command line'
    [cmdline]='a registry selector: pass it on the make command line only (make <target> KEY=...)'
)

declare -A seen=()
out=""
n=0
while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if [ "$n" -eq 1 ] && [[ "$line" == $'\xef\xbb\xbf'* ]]; then
        die "1: starts with a UTF-8 BOM (save the file without a BOM)"
    fi
    line="${line%$'\r'}"
    [[ ! "$line" =~ $re_ctrl ]] || die "$n: contains a control character (tab, CR, ...)"
    [[ ! "$line" =~ $re_blank ]] || continue
    [[ ! "$line" =~ $re_comment ]] || continue
    [[ ! "$line" =~ $re_export ]] || die "$n: 'export' prefix: .env is data, not shell; write KEY=VALUE (to export, use your shell)"
    [[ ! "$line" =~ $re_bundler ]] || die "$n: spaces around '=': write KEY=VALUE"
    [[ "$line" =~ $re_assign ]] || die "$n: not a KEY=VALUE line (allowed: KEY=VALUE, KEY=\"VALUE\", KEY='VALUE', blank lines, # comments)"
    k="${BASH_REMATCH[1]}" v="${BASH_REMATCH[2]}"
    [[ "$k" =~ $re_key ]] || die "$n: bad key"
    c="${class[$k]:-}"
    case "$c" in
        secret|shell|cmdline) die "$n: $k is not allowed in .env (${refusal[$c]})" ;;
        '') die "$n: $k is not allowed in .env (unknown key; allowed: $allowed)" ;;
    esac
    [ -z "${seen[$k]:-}" ] || die "$n: $k set twice (first on line ${seen[$k]})"
    seen[$k]="$n"
    if [[ "$v" == \"* ]]; then
        [[ "$v" =~ $re_dq ]] || die "$n: $k: a double-quoted value needs its closing \" and may not contain \", \\, \$ or a backtick (use '...')"
        v="${BASH_REMATCH[1]}"
    elif [[ "$v" == \'* ]]; then
        [[ "$v" =~ $re_sq ]] || die "$n: $k: a single-quoted value needs its closing ' and may not contain '"
        v="${BASH_REMATCH[1]}"
    else
        [[ ! "$v" =~ $re_unq_bad ]] || die "$n: $k: an unquoted value may not contain # \$ \` \\ \" or ' (quote it)"
        [[ ! "$v" =~ $re_ends_ws ]] || die "$n: $k: an unquoted value may not start or end with whitespace (quote it)"
    fi
    [[ "$v" =~ ${re_class[$c]} ]] || die "$n: $k: must be ${why_class[$c]}"
    out+="$k"$'\037'"$v"$'\036'
done < "$f"
printf '%s' "$out"
