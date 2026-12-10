#!/usr/bin/env bash
# Offline RED/GREEN proof of scripts/check-dotnet-support.sh: every arm of the
# rule against committed fixtures (scripts/testdata/releases-index-*.json) and
# throwaway manifest variants built from dotnet/.mise.toml. Each case asserts
# the exit code AND the verdict line AND (for a FAIL/WARN) the reason, so a
# different guard firing does not count as the intended RED.
set -euo pipefail

cd "$(dirname "$0")/.."
CHECK=scripts/check-dotnet-support.sh
FX=scripts/testdata
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Manifest variants (the real manifest is never edited).
cp dotnet/.mise.toml "$TMP/current.toml"
sed 's/^\]$/  "9.0.321",\n]/' dotnet/.mise.toml > "$TMP/eol9.toml"
sed 's/"10\.0\.[0-9]*"/"11.0.100"/' dotnet/.mise.toml > "$TMP/dup11.toml"
grep -q '"9.0.321"' "$TMP/eol9.toml" || { echo "HARNESS: eol9 variant not built"; exit 1; }
grep -q '"11.0.100"' "$TMP/dup11.toml" || { echo "HARNESS: dup11 variant not built"; exit 1; }

pass=0 failn=0
# case NAME EXPECTED_RC EXPECTED_VERDICT EXPECTED_REASON_REGEX INDEX MANIFEST [--pr]
case_() {
  local name="$1" want_rc="$2" want_verdict="$3" want_reason="$4" idx="$5" man="$6"; shift 6
  local out rc=0
  out="$(RELEASES_INDEX="$idx" DOTNET_MANIFEST="$man" RELEASES_INDEX_RETRIES=0 \
         RELEASES_INDEX_TIMEOUT=5 "$CHECK" "$@" 2>&1)" || rc=$?
  local verdict
  verdict="$(printf '%s\n' "$out" | grep -E '^check-dotnet-support: VERDICT=' || true)"
  if [ "$rc" = "$want_rc" ] && [[ "$verdict" == *"VERDICT=$want_verdict"* ]] \
     && { [ -z "$want_reason" ] || grep -qE "$want_reason" <<<"$out"; }; then
    pass=$((pass + 1)); printf 'ok   %-34s rc=%s %s\n' "$name ${1:-}" "$rc" "$verdict"
  else
    failn=$((failn + 1)); printf 'FAIL %-34s rc=%s (want %s %s /%s/)\n%s\n' \
      "$name ${1:-}" "$rc" "$want_rc" "$want_verdict" "$want_reason" "$out"
  fi
}

case_ current            0 PASS ''                                   "$FX/releases-index-current.json"       "$TMP/current.toml"
case_ current            0 PASS ''                                   "$FX/releases-index-current.json"       "$TMP/current.toml" --pr
case_ 10-maintenance     0 PASS ''                                   "$FX/releases-index-10-maintenance.json" "$TMP/current.toml"
case_ 9.0-pinned-eol     1 FAIL 'FAIL: pinned line 9\.0 is END OF LIFE' "$FX/releases-index-current.json"     "$TMP/eol9.toml"
case_ 9.0-pinned-eol     1 FAIL 'FAIL: pinned line 9\.0 is END OF LIFE' "$FX/releases-index-current.json"     "$TMP/eol9.toml" --pr
case_ 12.0-active        1 FAIL 'FAIL: supported line 12\.0'          "$FX/releases-index-12-active.json"     "$TMP/current.toml"
case_ 12.0-active        0 PASS 'WARN: supported line 12\.0'          "$FX/releases-index-12-active.json"     "$TMP/current.toml" --pr
case_ 12.0-preview       0 PASS ''                                   "$FX/releases-index-12-preview.json"    "$TMP/current.toml"
case_ unknown-phase      1 FAIL "unknown support-phase 'extended'"    "$FX/releases-index-unknown-phase.json" "$TMP/current.toml"
case_ unknown-phase      1 FAIL "unknown support-phase 'extended'"    "$FX/releases-index-unknown-phase.json" "$TMP/current.toml" --pr
case_ duplicate-line     1 FAIL 'line 11\.0 is pinned more than once' "$FX/releases-index-current.json"       "$TMP/dup11.toml"
case_ duplicate-line     1 FAIL 'line 11\.0 is pinned more than once' "$FX/releases-index-current.json"       "$TMP/dup11.toml" --pr
case_ malformed-json     1 FAIL 'cannot parse releases index'        "$FX/releases-index-malformed.json"     "$TMP/current.toml" --pr
case_ missing-index      1 FAIL 'releases index not found'           "$FX/does-not-exist.json"               "$TMP/current.toml" --pr
# Port 9 (discard) on loopback: connection refused, no network needed.
case_ unreachable-url    1 FAIL 'could not fetch'                    "http://127.0.0.1:9/releases-index.json" "$TMP/current.toml" --pr

echo "check-dotnet-support-test: $pass passed, $failn failed (of $((pass + failn)))"
[ "$failn" -eq 0 ] && [ "$pass" -eq 15 ]
