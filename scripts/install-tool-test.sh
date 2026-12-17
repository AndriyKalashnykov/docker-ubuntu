#!/usr/bin/env bash
# Offline fixture tests for scripts/install-tool.sh (part of `make lint`).
# A fake release tree served over file:// (INSTALL_TOOL_DOWNLOAD_BASE) holds, per
# tool, the asset (trivy: a tarball with a stub `trivy` printing "Version: <V>";
# cosign: a raw stub printing "GitVersion: v<V>") and a checksums file; each case
# breaks one thing. A `curl` shim first on PATH logs its argv and runs the real
# curl, so the flags are asserted, not assumed; its first CURL_FAILS calls fail with
# exit CURL_RC (default 28) and the line CURL_ERR instead (a timeout, a 404). A stub `cosign` (only on PATH
# in the --verify-signature cases) logs its argv and answers COSIGN_VERIFY_ERR
# (exit 1) or "Verified OK".
# Usage: scripts/install-tool-test.sh
set -euo pipefail

cd "$(dirname "$0")/.."
SCRIPT="$(pwd)/scripts/install-tool.sh"
[ -x "$SCRIPT" ] || { echo "HARNESS: $SCRIPT is not executable"; exit 1; }
REAL_CURL="$(command -v curl)" || { echo "HARNESS: curl not found"; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin" "$TMP/cosignbin"
# shellcheck disable=SC2016 # the stub body expands at stub run time
printf '%s\n' '#!/usr/bin/env bash' 'printf "curl %s\n" "$*" >>"$STUB_LOG"' \
  'n=$(grep -c "^curl " "$STUB_LOG" || true)' \
  'if [ "$n" -le "${CURL_FAILS:-0}" ]; then echo "${CURL_ERR:-curl: (28) Operation timed out after 90000 milliseconds with 0 bytes received}" >&2; exit "${CURL_RC:-28}"; fi' \
  "exec \"$REAL_CURL\" \"\$@\"" >"$TMP/bin/curl"
cat >"$TMP/cosignbin/cosign" <<'STUB'
#!/usr/bin/env bash
printf 'cosign %s\n' "$*" >>"$STUB_LOG"
if [ -n "${COSIGN_VERIFY_ERR:-}" ]; then echo "$COSIGN_VERIFY_ERR" >&2; exit 1; fi
echo "Verified OK" >&2
STUB
chmod +x "$TMP/bin/curl" "$TMP/cosignbin/cosign"

V=0.77.0 CV=3.1.5
# trivy_rel VERSION_PRINTED [MEMBER]: $TMP/rel/v$V with a tarball whose MEMBER
# (default trivy) prints "Version: VERSION_PRINTED", a matching checksums file and
# a (stub) signature bundle.
trivy_rel() {
  rm -rf "$TMP/rel/v$V" "$TMP/pkg"; mkdir -p "$TMP/rel/v$V" "$TMP/pkg"
  printf '#!/bin/sh\necho "Version: %s"\n' "$1" >"$TMP/pkg/${2:-trivy}"
  chmod +x "$TMP/pkg/${2:-trivy}"
  tar -czf "$TMP/rel/v$V/trivy_${V}_Linux-64bit.tar.gz" -C "$TMP/pkg" "${2:-trivy}"
  (cd "$TMP/rel/v$V" && sha256sum "trivy_${V}_Linux-64bit.tar.gz" >"trivy_${V}_checksums.txt"
   echo "0000000000000000000000000000000000000000000000000000000000000000  trivy_${V}_Linux-ARM64.tar.gz" >>"trivy_${V}_checksums.txt"
   echo '{"mediaType":"stub"}' >"trivy_${V}_checksums.txt.sigstore.json")
}
# cosign_rel VERSION_PRINTED: $TMP/rel/v$CV with a raw cosign-linux-amd64.
cosign_rel() {
  rm -rf "$TMP/rel/v$CV"; mkdir -p "$TMP/rel/v$CV"
  # shellcheck disable=SC2016 # $1 is the stub's own argument
  printf '#!/bin/sh\n[ "$1" = version ] || exit 9\necho "  ______"\necho "GitVersion:    %s"\n' "$1" >"$TMP/rel/v$CV/cosign-linux-amd64"
  (cd "$TMP/rel/v$CV" && sha256sum cosign-linux-amd64 >cosign_checksums.txt
   echo "1111111111111111111111111111111111111111111111111111111111111111  cosign-darwin-amd64" >>cosign_checksums.txt)
}

pass=0 failn=0
# case_ NAME WANT_RC WANT_ERE [VAR=V ...] -- ARGS
case_() {
  local name="$1" want_rc="$2" want="$3"; shift 3
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  rm -rf "$TMP/dest"; : >"$TMP/log"; : >"$TMP/ghpath"
  local rc=0 so
  so="$(env -u GITHUB_PATH -u INSTALL_TOOL_DIR -u GITHUB_ACTIONS -u INSTALL_TOOL_FETCH_ATTEMPTS -u INSTALL_TOOL_CURL_MAX_TIME \
        -u RETRY_ATTEMPTS -u RETRY_WAITS -u RETRY_ATTEMPT_TIMEOUT -u RETRY_KILL_GRACE PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" \
        INSTALL_TOOL_DOWNLOAD_BASE="file://$TMP/rel" INSTALL_TOOL_DIR="$TMP/dest" GITHUB_PATH="$TMP/ghpath" \
        INSTALL_TOOL_FETCH_WAITS=0 INSTALL_TOOL_VERIFY_WAITS=0 "${envs[@]}" "$SCRIPT" "$@" 2>"$TMP/err")" || rc=$?
  if [ "$rc" = "$want_rc" ] && [ -z "$so" ] && grep -qE -- "$want" "$TMP/err"; then
    pass=$((pass + 1)); printf 'ok   %-30s rc=%s\n' "$name" "$rc"
  else
    failn=$((failn + 1)); printf 'FAIL %-30s rc=%s stdout=[%s] (want rc=%s /%s/)\n' "$name" "$rc" "$so" "$want_rc" "$want"
    sed 's/^/     | /' "$TMP/err"
  fi
}
check() { # check NAME CONDITION-COMMAND...
  local name="$1"; shift
  if "$@"; then pass=$((pass + 1)); echo "ok     $name"; else failn=$((failn + 1)); echo "FAIL   $name"; fi
}
WITH_COSIGN="PATH=$TMP/bin:$TMP/cosignbin:$PATH"

# --- trivy -------------------------------------------------------------------
trivy_rel "$V"
case_ trivy-installs          0 "trivy $V installed" -- trivy "v$V"
check "binary installed and runs" test "$("$TMP/dest/trivy" --version)" = "Version: $V"
check "GITHUB_PATH gets the dir"  grep -qxF "$TMP/dest" "$TMP/ghpath"
check "curl: its own retry off, --max-time and a stall guard" \
  grep -qE -- '^curl -fsSL --show-error --retry 0 --max-time 90 --connect-timeout 10 --speed-limit 1024 --speed-time 30 -o ' "$TMP/log"
check "both files fetched, no bundle without --verify-signature" test "$(grep -c '^curl ' "$TMP/log")" = 2
check "each download went through scripts/retry.sh" test "$(grep -c 'install-tool: download .*: succeeded (attempt 1/3) attempts=1' "$TMP/err")" = 2
# A timed-out transfer is retried by the helper, visibly (a ::warning under Actions).
case_ timeout-retried-visible 0 "installed" GITHUB_ACTIONS=true CURL_FAILS=1 -- trivy "v$V"
check "retry annotated: ::warning title=retry:: on the retried download" \
  grep -qE '^::warning title=retry::install-tool: download trivy_0\.77\.0_checksums\.txt attempt 1/3: curl: \(28\) Operation timed out' "$TMP/err"
check "3 curl calls (1 failed + 2 ok)" test "$(grep -c '^curl ' "$TMP/log")" = 3
# A 404 is permanent: one call, no retry.
case_ http-404-permanent      1 'permanent error .*returned error: 404' CURL_FAILS=9 CURL_RC=22 \
  'CURL_ERR=curl: (22) The requested URL returned error: 404' -- trivy "v$V"
check "404: one curl call" test "$(grep -c '^curl ' "$TMP/log")" = 1
# The attempt timeout is max-time + 15 (helper backstop), and the knob reaches curl.
case_ max-time-knob           0 "installed" INSTALL_TOOL_CURL_MAX_TIME=7 -- trivy "v$V"
check "curl --max-time 7" grep -q -- '--retry 0 --max-time 7 ' "$TMP/log"
case_ exhausted               1 'download of .*checksums.txt failed .*exit 1' CURL_FAILS=9 INSTALL_TOOL_FETCH_ATTEMPTS=2 -- trivy "v$V"
check "exhausted: exactly INSTALL_TOOL_FETCH_ATTEMPTS curl calls" test "$(grep -c '^curl ' "$TMP/log")" = 2
case_ no-github-path          0 "installed" GITHUB_PATH= -- trivy "v$V"
check "no GITHUB_PATH, nothing written" test ! -s "$TMP/ghpath"

printf 'ffff  trivy_%s_Linux-64bit.tar.gz\n' "$V" >"$TMP/rel/v$V/trivy_${V}_checksums.txt"
case_ checksum-not-hex        1 'no single sha256' -- trivy "v$V"
trivy_rel "$V"
sed -i 's/^[0-9a-f]\{64\}  trivy_0.77.0_Linux-64bit/0000000000000000000000000000000000000000000000000000000000000001  trivy_0.77.0_Linux-64bit/' "$TMP/rel/v$V/trivy_${V}_checksums.txt"
case_ checksum-mismatch       1 'sha256 of trivy_0.77.0_Linux-64bit.tar.gz is .* the release says' -- trivy "v$V"
check "mismatch installs nothing" test ! -e "$TMP/dest/trivy"
trivy_rel "$V"
grep -v 'Linux-64bit' "$TMP/rel/v$V/trivy_${V}_checksums.txt" >"$TMP/s" && mv "$TMP/s" "$TMP/rel/v$V/trivy_${V}_checksums.txt"
case_ checksum-missing        1 'no single sha256' -- trivy "v$V"
trivy_rel 0.76.0
case_ wrong-version           1 "reports version '0.76.0', want $V" -- trivy "v$V"
check "wrong version leaves no binary" test ! -e "$TMP/dest/trivy"
trivy_rel "$V" not-trivy
case_ no-binary-in-archive    1 'has no trivy binary' -- trivy "v$V"
trivy_rel "$V"
rm "$TMP/rel/v$V/trivy_${V}_Linux-64bit.tar.gz"
case_ download-fails          1 'download of .*Linux-64bit.tar.gz failed' -- trivy "v$V"
check "download retried by the helper (3 attempts at the asset)" test "$(grep -c '^curl .*Linux-64bit.tar.gz' "$TMP/log")" = 3

# --- trivy --verify-signature (stub cosign) -------------------------------------
trivy_rel "$V"
case_ verify-ok               0 "signature verified" "$WITH_COSIGN" -- --verify-signature trivy "v$V"
check "verify-blob argv: bundle, release-workflow identity, issuer" grep -qE -- \
  "^cosign verify-blob --bundle .*/trivy_${V}_checksums\.txt\.sigstore\.json --certificate-identity https://github\.com/aquasecurity/trivy/\.github/workflows/reusable-release\.yaml@refs/tags/v${V} --certificate-oidc-issuer https://token\.actions\.githubusercontent\.com .*/trivy_${V}_checksums\.txt$" "$TMP/log"
check "verify fetched the bundle (3 downloads)" test "$(grep -c '^curl ' "$TMP/log")" = 3
case_ verify-bad-signature    1 'is not signed by' "$WITH_COSIGN" \
  'COSIGN_VERIFY_ERR=Error: failed to verify signature: invalid signature when validating ASN.1 encoded signature' -- --verify-signature trivy "v$V"
check "bad signature: one verify attempt (permanent), nothing installed" \
  test "$(grep -c '^cosign verify-blob' "$TMP/log")" = 1 -a ! -e "$TMP/dest/trivy"
case_ verify-transient-retried 1 'failed after 3 attempt' "$WITH_COSIGN" \
  'COSIGN_VERIFY_ERR=Error: getting trusted root: Get "https://tuf-repo-cdn.sigstore.dev/": EOF' -- --verify-signature trivy "v$V"
check "transient verify error retried 3 times" test "$(grep -c '^cosign verify-blob' "$TMP/log")" = 3
rm "$TMP/rel/v$V/trivy_${V}_checksums.txt.sigstore.json"
case_ verify-no-bundle        1 'download of .*checksums.txt.sigstore.json failed' "$WITH_COSIGN" -- --verify-signature trivy "v$V"
trivy_rel "$V"
case_ verify-without-cosign   1 'needs cosign on PATH' "PATH=$TMP/bin:/usr/bin:/bin" -- --verify-signature trivy "v$V"

# --- cosign ---------------------------------------------------------------------
cosign_rel "v$CV"
case_ cosign-installs         0 "cosign $CV installed" -- cosign "v$CV"
check "cosign binary runs" grep -q "GitVersion:    v$CV" <<<"$("$TMP/dest/cosign" version)"
check "cosign: two downloads, curl retry off + --max-time" test "$(grep -c -- '--retry 0 --max-time 90 ' "$TMP/log")" = 2
cosign_rel "v3.1.4"
case_ cosign-wrong-version    1 "reports version '3.1.4', want $CV" -- cosign "v$CV"
cosign_rel "v$CV"
printf 'x' >>"$TMP/rel/v$CV/cosign-linux-amd64"
case_ cosign-checksum-mismatch 1 'sha256 of cosign-linux-amd64 is' -- cosign "v$CV"
case_ cosign-no-signer        2 'no signer identity is known for cosign' -- --verify-signature cosign "v$CV"

# --- usage ----------------------------------------------------------------------
case_ bad-version-arg         2 'usage:' -- trivy "0.77.0"
case_ no-arg                  2 'usage:' --
case_ unknown-tool            2 "unknown tool 'crane'" -- crane "v1.0.0"
case_ bad-knob                2 'INSTALL_TOOL_FETCH_ATTEMPTS must be' INSTALL_TOOL_FETCH_ATTEMPTS=x -- trivy "v$V"
case_ bad-knob-zero           2 'INSTALL_TOOL_CURL_MAX_TIME must be' INSTALL_TOOL_CURL_MAX_TIME=0 -- trivy "v$V"
case_ bad-waits               2 'RETRY_WAITS must be' INSTALL_TOOL_FETCH_WAITS=x -- trivy "v$V"

echo "install-tool-test: $pass passed, $failn failed"
[ "$failn" -eq 0 ] && [ "$pass" -gt 0 ]
