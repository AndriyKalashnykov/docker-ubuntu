#!/usr/bin/env bash
# Every container scripts/smoke-image.sh starts must go through its labelled `dr`
# wrapper: the EXIT/INT trap removes containers by that label, so a raw
# `docker run` (a detached one, or a --rm one killed mid-run) is left behind.
# Fails when a non-comment line other than the dr() definition starts or creates a
# container directly: `docker run`, `docker container run`, `docker create`, also
# with global options before the verb (`docker --context x run`, `docker -H h run`);
# `command docker run` is caught too. Also RED-proves itself on every run: a copy with
# one dr call reverted to `docker run` must be counted.
# NOT caught (stated, not solved): a `\` continuation between `docker` and the verb;
# a quoted or escaped name ("docker", 'docker', \docker); docker reached through a
# variable or a substitution ($DOCKER, $(echo docker)); an option whose value starts
# with `-` before the verb.
# Usage: scripts/check-smoke-dr.sh [FILE]   (default: scripts/smoke-image.sh)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
f="${1:-$here/smoke-image.sh}"
[ -r "$f" ] || { echo "check-smoke-dr: ERROR: cannot read $f" >&2; exit 2; }
RAW='(^|[^a-z_])docker([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(container[[:space:]]+)?(run|create)([[:space:]]|$)'
DEF='[[:space:]]*dr\(\)[[:space:]]*\{'   # the dr() definition line (anchored where used)
CALL='(^|[^a-z_])dr[[:space:]]+-'

# raw FILE: print the offending lines (non-comment, not the dr() definition).
raw() { grep -nE "$RAW" "$1" | grep -vE "^[0-9]+:[[:space:]]*#" | grep -vE "^[0-9]+:$DEF" || true; }

ndef="$(grep -cE "^$DEF" "$f" || true)"
[ "$ndef" = 1 ] || { echo "check-smoke-dr: ERROR: expected exactly one dr() definition in $f, found $ndef" >&2; exit 2; }
ncall="$(grep -vE '^[[:space:]]*#' "$f" | grep -cE "$CALL" || true)"
[ "$ncall" -ge 1 ] || { echo "check-smoke-dr: ERROR: no dr call sites in $f (nothing checked)" >&2; exit 2; }

# Self-test: revert the first dr call to `docker run` in a copy; it must be found.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sed -E '0,/(^|[^a-z_])dr --/s//\1docker run --/' "$f" > "$tmp/reverted"
if cmp -s "$f" "$tmp/reverted"; then
  echo "check-smoke-dr: ERROR (self-test): could not revert a dr call in a copy of $f" >&2; exit 2
fi
bad="$(raw "$f")"
nbad="$(printf '%s' "$bad" | grep -c . || true)"
nred="$(raw "$tmp/reverted" | grep -c . || true)"
[ "$nred" = "$((nbad + 1))" ] || { echo "check-smoke-dr: ERROR (self-test): reverting one call moved the count $nbad -> $nred, not +1: the matcher is blind" >&2; exit 2; }

if [ -n "$bad" ]; then
  echo "check-smoke-dr: FAIL: raw docker run in $f (use dr, so the trap's label covers it):"
  printf '%s\n' "$bad" | sed 's/^/  /'
  exit 1
fi
echo "check-smoke-dr: PASS ($ncall dr call site(s), 0 raw docker run; self-test caught a reverted site)"
