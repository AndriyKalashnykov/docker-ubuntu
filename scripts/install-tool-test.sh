#!/usr/bin/env bash
# Offline fixture tests for scripts/install-tool.sh (part of `make lint`).
# A fake release tree served over file:// (INSTALL_TOOL_DOWNLOAD_BASE) holds, per
# tool, the asset (trivy: a tarball with a stub `trivy` printing "Version: <V>";
# cosign: a raw stub printing "GitVersion: v<V>") and a checksums file; each case
# breaks one thing. A `curl` shim first on PATH logs its argv and runs the real
# curl, so the retry flags are asserted, not assumed. A stub `cosign` (only on PATH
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
printf '%s\n' '#!/usr/bin/env bash' 'printf "curl %s\n" "$*" >>"$STUB_LOG"' "exec \"$REAL_CURL\" \"\$@\"" >"$TMP/bin/curl"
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
  so="$(env -u GITHUB_PATH -u INSTALL_TOOL_DIR -u GITHUB_ACTIONS PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" \
        INSTALL_TOOL_DOWNLOAD_BASE="file://$TMP/rel" INSTALL_TOOL_DIR="$TMP/dest" GITHUB_PATH="$TMP/ghpath" \
        INSTALL_TOOL_CURL_RETRIES=1 INSTALL_TOOL_CURL_RETRY_DELAY=0 INSTALL_TOOL_VERIFY_WAITS=0 "${envs[@]}" "$SCRIPT" "$@" 2>"$TMP/err")" || rc=$?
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
check "curl has --retry-all-errors, --max-time and a stall guard" \
  grep -qE -- '--retry 1 --retry-delay 0 --retry-all-errors --retry-max-time 60 --max-time 120 --connect-timeout 10 --speed-limit 1024 --speed-time 30' "$TMP/log"
check "both files fetched, no bundle without --verify-signature" test "$(grep -c '^curl ' "$TMP/log")" = 2
case_ default-retries-6       0 "installed" INSTALL_TOOL_CURL_RETRIES= INSTALL_TOOL_CURL_RETRY_DELAY= -- trivy "v$V"
check "default curl --retry 6 --retry-delay 5" grep -q -- '--retry 6 --retry-delay 5 --retry-all-errors' "$TMP/log"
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
check "download retried (curl ran with --retry 1)" grep -q -- '--retry 1 ' "$TMP/log"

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
check "cosign: two downloads, curl retry flags" test "$(grep -c -- '--retry-all-errors .*--max-time 120' "$TMP/log")" = 2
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
case_ bad-knob                2 'INSTALL_TOOL_CURL_RETRIES must be' INSTALL_TOOL_CURL_RETRIES=x -- trivy "v$V"

echo "install-tool-test: $pass passed, $failn failed"
[ "$failn" -eq 0 ] && [ "$pass" -gt 0 ]
