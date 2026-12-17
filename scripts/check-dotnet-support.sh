#!/usr/bin/env bash
# Check that the .NET SDK lines pinned in dotnet/.mise.toml are exactly the
# currently supported .NET channels.
#
# Why this exists: Renovate keeps each pinned line patched, but majors are
# disabled for dotnet-sdk on purpose (a major bump would turn 10.0.x into a
# second 11.0.x line, and that duplicate PASSES the smoke test). So nothing else
# notices when a new major ships or an old one goes end of life. This is that
# signal.
#
# Rule (one set comparison, fail closed). A "line" is MAJOR.MINOR, matching the
# index's channel-version ("11.0"):
#   - pinned lines must be distinct (two pins on one line fails, naming both);
#   - pinned lines must equal the channels whose support-phase is active or
#     maintenance;
#   - preview / go-live channels are ignored unless pinned;
#   - a pinned eol / preview / go-live channel, or a pinned line missing from
#     the index, fails;
#   - any other support-phase value fails, naming it (a vocabulary change in
#     the index must not pass silently);
#   - a fetch or parse failure fails.
#
# Modes:
#   (default)  strict, for the weekly workflow: a supported line that is not
#              pinned FAILS.
#   --pr       for PR/push CI: a supported line that is not pinned is only a
#              WARNING, so every 10.x/11.x patch PR does not go red the day a
#              new major goes GA. Every other finding still fails.
#
# Inputs (env):
#   RELEASES_INDEX          URL or file path of releases-index.json
#                           (default: the official .NET release-metadata URL)
#   DOTNET_MANIFEST         mise manifest to read (default: dotnet/.mise.toml)
#   RELEASES_INDEX_RETRIES  curl --retry   (default 3)
#   RELEASES_INDEX_TIMEOUT  curl --max-time seconds (default 30)
#
# Output: the pinned set, the supported set, then exactly one
#   check-dotnet-support: VERDICT=PASS|FAIL
# line. Exit 0 = pass (warnings allowed), 1 = fail, 2 = usage error.
# Needs python3 >= 3.11 (tomllib); curl when RELEASES_INDEX is a URL.
set -euo pipefail

RELEASES_INDEX="${RELEASES_INDEX:-https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json}"
DOTNET_MANIFEST="${DOTNET_MANIFEST:-dotnet/.mise.toml}"
RELEASES_INDEX_RETRIES="${RELEASES_INDEX_RETRIES:-3}"
RELEASES_INDEX_TIMEOUT="${RELEASES_INDEX_TIMEOUT:-30}"

MODE="strict"
case "$#:${1:-}" in
  0:) ;;
  1:--pr) MODE="pr" ;;
  *) echo "usage: $0 [--pr]" >&2; exit 2 ;;
esac

fail() { echo "FAIL: $*"; echo "check-dotnet-support: VERDICT=FAIL"; exit 1; }

command -v python3 >/dev/null 2>&1 || fail "python3 not found (needs >= 3.11 for tomllib)"
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' \
  || fail "python3 >= 3.11 required (tomllib)"
[ -f "$DOTNET_MANIFEST" ] || fail "manifest not found: $DOTNET_MANIFEST"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
INDEX_FILE="$TMP/releases-index.json"

case "$RELEASES_INDEX" in
  http://*|https://*)
    command -v curl >/dev/null 2>&1 || fail "curl not found (needed to fetch $RELEASES_INDEX)"
    if ! curl -fsSL --show-error --retry "$RELEASES_INDEX_RETRIES" --retry-connrefused --retry-all-errors --max-time "$RELEASES_INDEX_TIMEOUT" \
        -o "$INDEX_FILE" "$RELEASES_INDEX"; then
      fail "could not fetch $RELEASES_INDEX"
    fi
    ;;
  *)
    [ -f "$RELEASES_INDEX" ] || fail "releases index not found: $RELEASES_INDEX"
    cp -- "$RELEASES_INDEX" "$INDEX_FILE"
    ;;
esac

echo "check-dotnet-support: mode=$MODE manifest=$DOTNET_MANIFEST index=$RELEASES_INDEX"

# The python exit status is the verdict; it prints the verdict line itself.
# -I: isolated mode, so nothing in the cwd can shadow a stdlib module.
python3 -I - "$MODE" "$DOTNET_MANIFEST" "$INDEX_FILE" <<'PY'
import json
import sys
import tomllib

mode, manifest_path, index_path = sys.argv[1:4]
SUPPORTED = {"active", "maintenance"}
IGNORED = {"preview", "go-live"}
EOL = {"eol"}
KNOWN = SUPPORTED | IGNORED | EOL

errors, warnings = [], []


def finish():
    for w in warnings:
        print(f"WARN: {w}")
    for e in errors:
        print(f"FAIL: {e}")
    if errors:
        print("check-dotnet-support: VERDICT=FAIL")
        sys.exit(1)
    suffix = f" ({len(warnings)} warning(s))" if warnings else ""
    print(f"check-dotnet-support: VERDICT=PASS{suffix}")
    sys.exit(0)


def line_of(version):
    parts = str(version).split(".")
    if len(parts) < 2 or not parts[0].isdigit() or not parts[1].isdigit():
        return None
    return f"{int(parts[0])}.{int(parts[1])}"


def order(ln):
    return tuple(int(x) for x in ln.split("."))


# --- pinned side -------------------------------------------------------------
try:
    with open(manifest_path, "rb") as f:
        tools = tomllib.load(f).get("tools", {})
except (OSError, tomllib.TOMLDecodeError) as exc:
    errors.append(f"cannot parse {manifest_path}: {exc}")
    finish()

pins = tools.get("dotnet")
if isinstance(pins, str):
    pins = [pins]
if not isinstance(pins, list) or not pins or not all(isinstance(p, str) and p for p in pins):
    errors.append(f"{manifest_path}: [tools] dotnet must be a non-empty version or list of versions, got {pins!r}")
    finish()

pinned = {}
for p in pins:
    ln = line_of(p)
    if ln is None:
        errors.append(f"pinned version {p!r} is not MAJOR.MINOR.PATCH")
        continue
    pinned.setdefault(ln, []).append(p)
for ln in sorted(pinned, key=order):
    if len(pinned[ln]) > 1:
        errors.append(f"line {ln} is pinned more than once: {', '.join(pinned[ln])} (one version per line)")

# --- index side --------------------------------------------------------------
try:
    with open(index_path, "rb") as f:
        rows = json.load(f)["releases-index"]
    if not isinstance(rows, list):
        raise TypeError("'releases-index' is not a list")
except (OSError, ValueError, KeyError, TypeError) as exc:
    errors.append(f"cannot parse releases index: {exc!r}")
    finish()

phases = {}
for row in rows:
    try:
        ch, ph = row["channel-version"], row["support-phase"]
    except (KeyError, TypeError):
        errors.append(f"releases index row lacks channel-version/support-phase: {row!r}")
        continue
    ln = line_of(ch)
    if ln is None:
        errors.append(f"releases index channel-version {ch!r} is not MAJOR.MINOR")
        continue
    if ph not in KNOWN:
        errors.append(f"channel {ln} has unknown support-phase {ph!r} "
                      f"(known: {', '.join(sorted(KNOWN))}); update this check")
    phases[ln] = ph

if not phases:
    errors.append("releases index lists no channels")
    finish()

supported = {ln for ln, ph in phases.items() if ph in SUPPORTED}
if not supported:
    errors.append("releases index lists no active/maintenance channel; refusing to pass on an empty set")

print("pinned lines:    " + (", ".join(f"{ln} ({', '.join(pinned[ln])})"
                                       for ln in sorted(pinned, key=order, reverse=True)) or "(none)"))
print("supported lines: " + (", ".join(f"{ln} ({phases[ln]})"
                                       for ln in sorted(supported, key=order, reverse=True)) or "(none)"))
print(f"index channels:  {len(phases)} checked; phases seen: {', '.join(sorted(set(phases.values())))}")

for ln in sorted(set(pinned) - supported, key=order):
    ph = phases.get(ln)
    if ph is None:
        errors.append(f"pinned line {ln} is not in the releases index")
    elif ph in EOL:
        errors.append(f"pinned line {ln} is END OF LIFE; drop it from {manifest_path}")
    elif ph in IGNORED:
        errors.append(f"pinned line {ln} is {ph}, not supported; do not ship it")
    else:
        # Fail closed: every pinned line outside the supported set is an error,
        # whatever its phase (an unknown phase is also reported above).
        errors.append(f"pinned line {ln} is {ph!r}, not active/maintenance; do not ship it")

for ln in sorted(supported - set(pinned), key=order):
    msg = (f"supported line {ln} ({phases[ln]}) is not pinned; add it to {manifest_path} "
           f"(newest first) and drop any line that has gone EOL")
    (warnings if mode == "pr" else errors).append(msg)

finish()
PY
