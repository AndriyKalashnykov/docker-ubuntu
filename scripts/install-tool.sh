#!/usr/bin/env bash
# Install a pinned release binary with retried, checksum-verified downloads:
#   scripts/install-tool.sh [--verify-signature] <tool> <vX.Y.Z>
#   CI: scripts/install-tool.sh cosign "$COSIGN_VERSION"
#       scripts/install-tool.sh --verify-signature trivy "$TRIVY_CLI_VERSION"
#
# One installer, one row per tool (TOOLS below), for the CLIs CI used to get from an
# action's own setup, whose download is single-shot or unbounded:
#   trivy   aquasecurity/trivy-action's setup downloads trivy single-shot (a hung
#           download failed main once in the week of 2026-12-16). Every trivy-action
#           step sets `skip-setup-trivy: true` and uses this binary from PATH.
#   cosign  sigstore/cosign-installer v4.1.4 retries (curl --retry 6
#           --retry-max-time 120) but sets no --max-time, so one hung transfer is
#           never cut and never retried.
# scripts/check-net-retry.sh fails a trivy-action step without skip-setup-trivy, or a
# job that uses trivy-action without running this script for trivy first.
#
# Per tool: download the release asset and the release's checksums file, verify the
# asset's sha256 against it, install the binary into INSTALL_TOOL_DIR, assert its
# own version output reports the pin, and append INSTALL_TOOL_DIR to $GITHUB_PATH
# when that is set. Every download runs through scripts/retry.sh (the one retry
# helper: bounded attempts, a per-attempt timeout with a kill, a ::warning per
# retried attempt, an HTTP 404 permanent), each attempt ONE curl with its own retry
# OFF, a per-transfer --max-time and a stall guard (under 1 KiB/s for 30 s is
# aborted, then retried by the helper), so a hang cannot eat the job and a retried
# green is visible in the run. Not curl's --retry: its retries are silent, and
# with --retry-max-time below --max-time a transfer that ran into --max-time was
# never retried at all (measured, curl 8.18: --retry-max-time 60 --max-time 120).
#
# TRUST. The checksums file comes from the same release as the asset, so the sha256
# check proves INTEGRITY (an intact, complete download of what the release holds),
# not AUTHENTICITY. --verify-signature adds authenticity for a tool whose row names
# a signer: the checksums file is checked with `cosign verify-blob` against the
# release's <checksums>.sigstore.json bundle, the Fulcio certificate identity being
# the tool's own release workflow (trivy: .github/workflows/reusable-release.yaml
# @refs/tags/<tag>, issuer token.actions.githubusercontent.com; measured on v0.77.0:
# "Verified OK", and a one-byte change to the checksums file fails with "invalid
# signature"). It needs a `cosign` on PATH, so it is used only where cosign was
# installed first (the build job). cosign itself, and trivy in the static-check and
# secrets jobs, are integrity-only. That is a step down for cosign from
# cosign-installer, which verified the release with a bootstrap cosign pinned by
# sha256: a sha256 pinned here would break every Renovate bump of COSIGN_VERSION
# (the github-releases datasource bumps the version, not a digest).
#
# Tunables (environment):
#   INSTALL_TOOL_DIR            where the binary goes      (default $RUNNER_TEMP/<tool>-bin)
#   INSTALL_TOOL_DOWNLOAD_BASE  release download URL prefix, ".../<tag>/<file>" is
#                               appended (default: the tool's GitHub releases; the
#                               tests point it at file://)
#   INSTALL_TOOL_FETCH_ATTEMPTS      attempts per download, 1-99           (default 3)
#   INSTALL_TOOL_FETCH_WAITS         seconds between them               (default "5 15")
#   INSTALL_TOOL_CURL_MAX_TIME       curl --max-time per attempt, seconds  (default 90:
#                                    the ~60 MB trivy tarball took a few seconds here)
#   INSTALL_TOOL_CURL_CONNECT_TIMEOUT curl --connect-timeout, seconds      (default 10)
#   The helper's per-attempt timeout is INSTALL_TOOL_CURL_MAX_TIME + 15 s (a backstop
#   behind curl's own --max-time), kill grace 5 s.
#   INSTALL_TOOL_VERIFY_ATTEMPT_TIMEOUT  seconds per `cosign verify-blob` attempt under
#                                    scripts/retry.sh (3 attempts; it
#                                    fetches the Sigstore trust root)      (default 60)
#   INSTALL_TOOL_VERIFY_WAITS        seconds between those attempts   (default "5 10")
# Budget: one download, every attempt timing out = attempts x (max-time + 15 + 5
# kill grace) + waits = 3 x (90 + 15 + 5) + 5 + 15 = 350 s.
#   cosign: 2 downloads = 700 s.  trivy: 2 downloads = 700 s; with --verify-signature
#   + 1 bundle download (350 s) + verify 3 x (60 + 30) + 5 + 10 = 285 s = 1335 s.
# Exit: 0 installed; 1 download, signature, checksum, archive or version failure;
# 2 usage or a bad tunable.
set -euo pipefail

me="install-tool"
usage() { echo "usage: $0 [--verify-signature] <trivy|cosign> v<X.Y.Z>" >&2; exit 2; }
verify=0
if [ "${1:-}" = --verify-signature ]; then verify=1; shift; fi
[ "$#" -eq 2 ] || usage
tool="$1"
[[ $2 =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || usage
tag="$2" ver="${BASH_REMATCH[1]}"

# TOOLS: base URL | asset | checksums file | kind (tar:<member> or raw) | signer
# identity of the checksums file ('' = none known). ${ver}/${tag} are filled in.
case "$tool" in
  trivy)
    def_base="https://github.com/aquasecurity/trivy/releases/download"
    asset="trivy_${ver}_Linux-64bit.tar.gz" sums="trivy_${ver}_checksums.txt" kind="tar:trivy"
    signer="https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/${tag}" ;;
  cosign)
    def_base="https://github.com/sigstore/cosign/releases/download"
    asset="cosign-linux-amd64" sums="cosign_checksums.txt" kind="raw" signer="" ;;
  *) echo "$me: unknown tool '$tool' (known: trivy, cosign)" >&2; exit 2 ;;
esac
if [ "$verify" = 1 ] && [ -z "$signer" ]; then
  echo "$me: --verify-signature: no signer identity is known for $tool" >&2; exit 2
fi

for v in INSTALL_TOOL_FETCH_ATTEMPTS INSTALL_TOOL_CURL_MAX_TIME INSTALL_TOOL_CURL_CONNECT_TIMEOUT INSTALL_TOOL_VERIFY_ATTEMPT_TIMEOUT; do
  val="${!v:-}"
  [ -z "$val" ] || [[ $val =~ ^[1-9][0-9]{0,4}$ ]] || { echo "$me: $v must be a whole number >= 1 (seconds or a count), got '$val'" >&2; exit 2; }
done
fetch_attempts="${INSTALL_TOOL_FETCH_ATTEMPTS:-3}"
fetch_waits="${INSTALL_TOOL_FETCH_WAITS-5 15}"
max_time="${INSTALL_TOOL_CURL_MAX_TIME:-90}"
dest="${INSTALL_TOOL_DIR:-${RUNNER_TEMP:?set RUNNER_TEMP or INSTALL_TOOL_DIR}/${tool}-bin}"
base="${INSTALL_TOOL_DOWNLOAD_BASE:-$def_base}"
here="$(cd "$(dirname "$0")" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# fetch FILE: one download through scripts/retry.sh; curl's own retry stays off
# (--retry 0), so every retry is the helper's (visible, stop list, timeout). A 404
# is permanent (the pinned release has no such file); anything else is retried.
fetch() {
  local rc=0
  echo "$me: downloading $base/$tag/$1" >&2
  RETRY_ATTEMPTS="$fetch_attempts" RETRY_WAITS="$fetch_waits" RETRY_ATTEMPT_TIMEOUT="$((max_time + 15))" RETRY_KILL_GRACE=5 \
    "$here/retry.sh" --name "$me: download $1" --permanent 'returned error: 404' \
    -- curl -fsSL --show-error --retry 0 --max-time "$max_time" \
       --connect-timeout "${INSTALL_TOOL_CURL_CONNECT_TIMEOUT:-10}" --speed-limit 1024 --speed-time 30 \
       -o "$work/$1" "$base/$tag/$1" || rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: $me: download of $base/$tag/$1 failed (scripts/retry.sh exit $rc)" >&2; [ "$rc" -eq 2 ] && exit 2; exit 1; }
}
fetch "$sums"
if [ "$verify" = 1 ]; then
  command -v cosign >/dev/null 2>&1 \
    || { echo "ERROR: $me: --verify-signature needs cosign on PATH (install it first: $0 cosign <version>)" >&2; exit 1; }
  fetch "$sums.sigstore.json"
  rc=0
  RETRY_ATTEMPTS=3 RETRY_WAITS="${INSTALL_TOOL_VERIFY_WAITS-5 10}" RETRY_ATTEMPT_TIMEOUT="${INSTALL_TOOL_VERIFY_ATTEMPT_TIMEOUT:-60}" \
    "$here/retry.sh" --name "$me: cosign verify-blob $sums" \
    --permanent 'invalid signature|failed to verify|none of the expected identities|expected identity|certificate identity' \
    -- cosign verify-blob --bundle "$work/$sums.sigstore.json" \
       --certificate-identity "$signer" --certificate-oidc-issuer https://token.actions.githubusercontent.com \
       "$work/$sums" || rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: $me: $sums is not signed by $signer (cosign verify-blob, exit $rc)" >&2; exit 1; }
  echo "$me: $sums signature verified ($signer)" >&2
fi
fetch "$asset"

want="$(awk -v f="$asset" '$2 == f || $2 == "*" f { print $1 }' "$work/$sums")"
[[ $want =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: $me: no single sha256 for $asset in $sums (got '$want')" >&2; exit 1; }
got="$(sha256sum "$work/$asset" | awk '{ print $1 }')"
[ "$got" = "$want" ] || { echo "ERROR: $me: sha256 of $asset is $got, the release says $want" >&2; exit 1; }
echo "$me: $asset sha256 $got matches $sums" >&2

mkdir -p "$work/x" "$dest"
case "$kind" in
  tar:*)
    member="${kind#tar:}"
    tar -xzf "$work/$asset" -C "$work/x" "$member" 2>/dev/null && [ -f "$work/x/$member" ] \
      || { echo "ERROR: $me: $asset has no $member binary" >&2; exit 1; }
    bin="$work/x/$member" ;;
  raw) bin="$work/$asset" ;;
esac
install -m 0755 "$bin" "$dest/$tool"
case "$tool" in
  trivy) reported="$("$dest/$tool" --version 2>/dev/null | awk '/^Version:/ { print $2; exit }' || true)" ;;
  cosign) reported="$("$dest/$tool" version 2>/dev/null | awk '/^GitVersion:/ { sub(/^v/, "", $2); print $2; exit }' || true)" ;;
esac
if [ "$reported" != "$ver" ]; then
  rm -f "$dest/$tool"
  echo "ERROR: $me: $dest/$tool reports version '$reported', want $ver (removed)" >&2
  exit 1
fi
if [ -n "${GITHUB_PATH:-}" ]; then printf '%s\n' "$dest" >>"$GITHUB_PATH"; fi
echo "$me: $tool $ver installed at $dest/$tool" >&2
