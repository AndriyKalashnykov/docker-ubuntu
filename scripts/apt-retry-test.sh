#!/usr/bin/env bash
# SC2016: the single-quoted $APT_RETRY_LOG / "$?" are literal container shell text.
# shellcheck disable=SC2016
# Behaviour test of base/build/apt-retry.sh against a fake, signed apt mirror that
# misbehaves the way the Ubuntu archive does mid-publish (LOCAL ONLY: CI does not
# run it; it needs docker with --network host, python3, gpg, dpkg-deb and gzip on
# the host, and the image base/Dockerfile's FROM pulls, registry prefix included, pulled if
# absent).
#
# The mirror (python, 127.0.0.1, a random port) counts update attempts by its
# InRelease requests and is "healed" after HEAL of them:
#   index  until healed: by-hash Packages.gz 404, by-path Packages.gz is the
#          previous (stale) one -> "File has unexpected size ... Mirror sync in
#          progress?" (the CI failure, measured)
#   deb    until healed: the .deb 404s
#   ok     always healthy
# Each case runs the Dockerfile loop shape (the one check-apt-retry enforces) in
# the pinned ubuntu image, under bash -o pipefail (base/go), bash -c (dotnet) or sh:
#   control        plain `apt-get update && apt-get install`, never healed: rc 100 +
#                  "Mirror sync in progress?" (proves the fixture reproduces the fault)
#   heals-*        index healed after 1 attempt: rc 0, exactly one retry line
#   never          never healed, 3 attempts: rc 100, two retry lines (1s, 2s), the
#                  exact final message, 3 attempts made
#   never-last-rc  never healed, 2 attempts, the step ending `|| (exit 42)`: rc 42,
#                  the last attempt's own status (not a fixed 100)
#   healthy        rc 0, one attempt, no apt-retry line, apt output still printed
#   deb-heals      .deb 404 healed after 1 attempt: rc 0, one retry
#   deterministic  `install nosuchpkg` on a healthy mirror: fails on attempt 1 with
#                  apt's rc 100, "not retrying", no retry
#   bad-attempts   APT_RETRY_ATTEMPTS=abc: rc 2 with the variable named
#   bad-delay      APT_RETRY_BASE_DELAY=-1: same; both leave no /tmp/apt-retry.* log
# It does NOT test a real `docker build` RUN (same shell forms, run by docker run),
# the real Ubuntu archive, or the get.docker.com step (its apt errors reach the log
# on stderr: the script silences only stdout, read in get.docker.com).
# Usage: scripts/apt-retry-test.sh
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
for t in docker python3 gpg dpkg-deb gzip sha256sum; do
  command -v "$t" >/dev/null 2>&1 || { echo "apt-retry-test: ERROR: $t not found on the host" >&2; exit 2; }
done
# from_image DOCKERFILE: the image its (single) FROM pulls, with ${UBUNTU_VERSION} and
# ${UBUNTU_DIGEST} replaced by the file's ARG defaults; not exactly one FROM, or any
# ${…} left unresolved, is an error. So the test runs the image base builds on,
# whatever registry prefix its FROM carries (mirror.gcr.io/library/ubuntu:…, ubuntu:…).
from_image() {
  local f=$1 ver dig from nfrom
  ver="$(sed -n 's/^ARG UBUNTU_VERSION="\(.*\)"$/\1/p' "$f")"
  dig="$(sed -n 's/^ARG UBUNTU_DIGEST="\(.*\)"$/\1/p' "$f")"
  nfrom="$(grep -ciE '^[[:space:]]*FROM[[:space:]]' "$f" || true)"
  [ "$nfrom" = 1 ] || { echo "apt-retry-test: ERROR: $f has $nfrom FROM lines, want 1" >&2; return 2; }
  from="$(sed -nE 's/^[[:space:]]*[Ff][Rr][Oo][Mm][[:space:]]+([^[:space:]]+).*$/\1/p' "$f")"
  from="${from//\$\{UBUNTU_VERSION\}/$ver}"
  from="${from//\$\{UBUNTU_DIGEST\}/$dig}"
  case "$from" in
    '' | *'$'* | *:@* | *@ | *:)
      echo "apt-retry-test: ERROR: cannot resolve the FROM of $f (got '$from')" >&2; return 2 ;;
  esac
  printf '%s\n' "$from"
}
# Self-check of from_image on both FROM shapes (and an unresolvable one) before
# trusting it on the real file.
FX="$(mktemp -d)"
printf 'ARG UBUNTU_VERSION="9.9"\nARG UBUNTU_DIGEST="sha256:ab"\nFROM mirror.gcr.io/library/ubuntu:${UBUNTU_VERSION}@${UBUNTU_DIGEST}\n' > "$FX/m"
printf 'ARG UBUNTU_VERSION="9.9"\nARG UBUNTU_DIGEST="sha256:ab"\nFROM ubuntu:${UBUNTU_VERSION}@${UBUNTU_DIGEST} AS base\n' > "$FX/p"
printf 'ARG UBUNTU_VERSION="9.9"\nFROM ubuntu:${UBUNTU_VERSION}@${UBUNTU_DIGEST}\n' > "$FX/bad"
got_m="$(from_image "$FX/m")" || true
got_p="$(from_image "$FX/p")" || true
rc_bad=0; got_bad="$(from_image "$FX/bad" 2>/dev/null)" || rc_bad=$?
rm -rf "$FX"
if [ "$got_m" != "mirror.gcr.io/library/ubuntu:9.9@sha256:ab" ] || [ "$got_p" != "ubuntu:9.9@sha256:ab" ] \
  || [ "$rc_bad" != 2 ] || [ -n "$got_bad" ]; then
  echo "apt-retry-test: ERROR: from_image self-check failed (mirror '$got_m', plain '$got_p', no-digest rc $rc_bad '$got_bad')" >&2
  exit 2
fi
echo "ok    from_image (mirror.gcr.io/library/ubuntu:…, plain ubuntu:…, unresolved digest refused)"
IMG="$(from_image base/Dockerfile)" || exit 2
echo "image: $IMG"
# Retried, and no pull when present (scripts/docker-pull-retry.sh checks presence).
"$ROOT/scripts/docker-pull-retry.sh" "$IMG" || exit 2

TMP="$(mktemp -d)"
LABEL="apt-retry-test=$$"
SRV_PID=""
cleanup() {
  if [ -n "$SRV_PID" ]; then kill "$SRV_PID" 2>/dev/null || true; fi
  ids="$(docker ps -aq --filter "label=$LABEL" 2>/dev/null || true)"
  # shellcheck disable=SC2086  # one id per word, split on purpose
  if [ -n "$ids" ]; then docker rm -f $ids >/dev/null 2>&1 || true; fi
  GNUPGHOME="$TMP/gnupg" gpgconf --kill all 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

# --- fixture: a one-package signed repo, a current and a stale index -------------
R="$TMP/repo"
mkdir -p "$R" "$TMP/pkg/DEBIAN" "$TMP/gnupg"
chmod 700 "$TMP/gnupg"
printf 'Package: foo\nVersion: 1.1\nArchitecture: all\nMaintainer: t <t@example.invalid>\nDescription: apt-retry-test fixture\n' \
  > "$TMP/pkg/DEBIAN/control"
dpkg-deb --root-owner-group --build "$TMP/pkg" "$R/foo.deb" >/dev/null
{ cat "$TMP/pkg/DEBIAN/control"
  printf 'Filename: pool/main/f/foo/foo_1.1_all.deb\nSize: %s\nSHA256: %s\n' \
    "$(stat -c %s "$R/foo.deb")" "$(sha256sum "$R/foo.deb" | cut -d' ' -f1)"; } > "$R/Packages.new"
printf 'Package: foo\nVersion: 1.0\nArchitecture: all\nFilename: pool/main/f/foo/foo_1.0_all.deb\nSize: 1\nSHA256: 00\nDescription: old\n' \
  > "$R/Packages.old"
gzip -9nc "$R/Packages.new" > "$R/Packages.gz.new"
gzip -9nc "$R/Packages.old" > "$R/Packages.gz.old"
line() { printf ' %s %s %s\n' "$(sha256sum "$1" | cut -d' ' -f1)" "$(stat -c %s "$1")" "$2"; }
{ printf 'Origin: Fake\nLabel: Fake\nSuite: fake\nCodename: fake\nDate: %s\nArchitectures: amd64\nComponents: main\nAcquire-By-Hash: yes\nSHA256:\n' \
    "$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
  line "$R/Packages.gz.new" main/binary-amd64/Packages.gz
  line "$R/Packages.new" main/binary-amd64/Packages; } > "$R/Release"
export GNUPGHOME="$TMP/gnupg"
gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
  --quick-gen-key 'apt-retry-test <t@example.invalid>' ed25519 sign never 2>/dev/null
gpg --batch --quiet --export > "$R/key.gpg"
gpg --batch --quiet --pinentry-mode loopback --passphrase '' --clearsign -o "$R/InRelease" "$R/Release"
unset GNUPGHOME

cat > "$TMP/srv.py" <<'PY'
import hashlib, http.server, os, re, sys, threading
root, kind, heal, portfile = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
lock = threading.Lock(); state = {"n": 0}
def rd(n): return open(os.path.join(root, n), "rb").read()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body=b""):
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def do_HEAD(self): self.do_GET()
    def do_GET(self):
        p = self.path.split("?")[0]
        with lock:
            if p.endswith("/InRelease"): state["n"] += 1
            n = state["n"]
        healed = kind == "ok" or n > heal
        sys.stderr.write("attempt=%d healed=%s %s %s\n" % (n, healed, self.command, p)); sys.stderr.flush()
        if p.endswith("/InRelease"): return self.send(200, rd("InRelease"))
        if "/by-hash/" in p:
            h = p.rsplit("/", 1)[1]
            for f in ("Packages.gz.new", "Packages.gz.old"):
                b = rd(f)
                if hashlib.sha256(b).hexdigest() == h:
                    if f.endswith(".new") and kind == "index" and not healed: return self.send(404)
                    return self.send(200, b)
            return self.send(404)
        if p.endswith("/binary-amd64/Packages.gz"):
            stale = kind == "index" and not healed
            return self.send(200, rd("Packages.gz.old" if stale else "Packages.gz.new"))
        if p.endswith(".deb"):
            if kind == "deb" and not healed: return self.send(404)
            return self.send(200, rd("foo.deb"))
        return self.send(404)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(portfile + ".tmp", "w").write(str(s.server_address[1])); os.rename(portfile + ".tmp", portfile)
s.serve_forever()
PY

# serve KIND HEAL: start a fresh mirror (attempt counter at 0), wait for its port.
serve() {
  rm -f "$TMP/port"
  python3 -I "$TMP/srv.py" "$R" "$1" "$2" "$TMP/port" 2> "$TMP/srv.log" &
  SRV_PID=$!
  local _
  for _ in $(seq 50); do
    if [ -s "$TMP/port" ]; then break; fi
    sleep 0.1
  done
  [ -s "$TMP/port" ] || { echo "apt-retry-test: ERROR: the fake mirror did not start" >&2; cat "$TMP/srv.log" >&2; exit 2; }
  printf 'deb [signed-by=/k/key.gpg] http://127.0.0.1:%s/r fake main\n' "$(cat "$TMP/port")" > "$TMP/sources.list"
}
stop() { kill "$SRV_PID" 2>/dev/null || true; wait "$SRV_PID" 2>/dev/null || true; SRV_PID=""; }

# The Dockerfile loop shape (scripts/check-apt-retry.sh enforces it in every Dockerfile).
loop() {
  printf '%s' '. /usr/local/lib/docker-ubuntu/apt-retry.sh && until { apt-get update && apt-get install -y --no-install-recommends '"$1"'; } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done && apt_retry_done'
}

# loopb BODY: the same loop shape around an arbitrary step BODY.
loopb() {
  printf '%s' '. /usr/local/lib/docker-ubuntu/apt-retry.sh && until { '"$1"'; } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done && apt_retry_done'
}

# run SHELLFORM CMD [ENV=VAL...]: run CMD in the image against the mirror; sets RC, OUT.
run() {
  local shellform=$1 cmd=$2
  shift 2
  local envs=() e
  for e in "$@"; do envs+=(-e "$e"); done
  RC=0
  # shellcheck disable=SC2086  # SHELLFORM is a word list on purpose
  OUT="$(docker run --rm --label "$LABEL" --network host "${envs[@]}" \
    -v "$ROOT/base/build/apt-retry.sh:/usr/local/lib/docker-ubuntu/apt-retry.sh:ro" \
    -v "$R/key.gpg:/k/key.gpg:ro" -v "$TMP/sources.list:/etc/apt/sources.list:ro" \
    "$IMG" $shellform "rm -f /etc/apt/sources.list.d/*; $cmd" 2>&1)" || RC=$?
}
attempts() { grep -c '/InRelease$' "$TMP/srv.log" || true; }

n=0 wrong=0
# shellcheck disable=SC2034  # read by the eval'd checks below
FINAL='apt-retry: apt-get failed on all 3 attempts; if the errors above say "Mirror sync in progress?", "Hash Sum mismatch" or "404  Not Found", the Ubuntu archive is mid-publish: re-run later. Any other error is not transient.'
# check NAME COND...: every COND (a shell test string) must hold.
check() {
  local name=$1 c bad=""
  shift
  n=$((n + 1))
  for c in "$@"; do
    if ! eval "$c"; then bad="$bad
      failed: $c"; fi
  done
  if [ -z "$bad" ]; then
    echo "ok    $name (rc $RC, attempts $(attempts))"
  else
    wrong=$((wrong + 1))
    echo "WRONG $name (rc $RC, attempts $(attempts)):$bad"
    printf '%s\n' "$OUT" | sed 's/^/      | /'
  fi
}
has() { grep -qF -- "$1" <<<"$OUT"; }
count() { grep -cF -- "$1" <<<"$OUT" || true; }

serve index 999
run 'bash -o pipefail -c' 'apt-get update && apt-get install -y --no-install-recommends foo'
stop
check control '[ "$RC" = 100 ]' 'has "Mirror sync in progress?"' '! has "apt-retry:"'

for sf in 'bash -o pipefail -c' 'bash -c' 'sh -c'; do
  serve index 1
  run "$sf" "$(loop foo) && dpkg -s foo >/dev/null && echo FOO-INSTALLED" APT_RETRY_BASE_DELAY=1
  stop
  check "heals ($sf)" '[ "$RC" = 0 ]' 'has FOO-INSTALLED' '[ "$(attempts)" = 2 ]' \
    '[ "$(count "apt-retry: attempt 1/4 failed; retrying in 1s")" = 1 ]' '[ "$(count "apt-retry:")" = 1 ]' \
    'has "Mirror sync in progress?"' 'has "Setting up foo"'
done

serve index 999
run 'bash -o pipefail -c' "$(loop foo)" APT_RETRY_ATTEMPTS=3 APT_RETRY_BASE_DELAY=1
stop
check never '[ "$RC" = 100 ]' '[ "$(attempts)" = 3 ]' \
  'has "apt-retry: attempt 1/3 failed; retrying in 1s"' 'has "apt-retry: attempt 2/3 failed; retrying in 2s"' \
  '! has "attempt 3/3 failed; retrying"' '[ "$(grep -cxF -- "$FINAL" <<<"$OUT" || true)" = 1 ]' \
  '[ "$(count "Mirror sync in progress?")" -ge 3 ]'

serve index 999
run 'bash -o pipefail -c' "$(loopb 'apt-get update || (exit 42)')" APT_RETRY_ATTEMPTS=2 APT_RETRY_BASE_DELAY=1
stop
check never-last-rc '[ "$RC" = 42 ]' '[ "$(attempts)" = 2 ]' 'has "apt-retry: attempt 1/2 failed; retrying in 1s"' \
  'has "apt-retry: apt-get failed on all 2 attempts"' '[ "$(count "Mirror sync in progress?")" -ge 2 ]'

serve ok 0
run 'bash -o pipefail -c' "$(loop foo) && echo DONE"
stop
check healthy '[ "$RC" = 0 ]' '[ "$(attempts)" = 1 ]' '! has "apt-retry:"' 'has "Setting up foo"' 'has DONE'

serve deb 1
run 'bash -c' "$(loop foo) && dpkg -s foo >/dev/null && echo FOO-INSTALLED" APT_RETRY_BASE_DELAY=1
stop
check deb-heals '[ "$RC" = 0 ]' 'has FOO-INSTALLED' '[ "$(attempts)" = 2 ]' 'has "404  Not Found"' \
  '[ "$(count "apt-retry: attempt 1/4 failed; retrying in 1s")" = 1 ]'

serve ok 0
run 'bash -o pipefail -c' "$(loop nosuchpkg)" APT_RETRY_BASE_DELAY=1
stop
check deterministic '[ "$RC" = 100 ]' '[ "$(attempts)" = 1 ]' 'has "Unable to locate package nosuchpkg"' \
  'has "apt-retry: attempt 1 failed (exit 100) with no transient mirror error in its output; not retrying"' \
  '! has "retrying in"'

serve index 999
# The loop runs in a subshell so the outer shell can count the logs left in /tmp
# after the helper's exit 2 (each exit path removes its log).
LEFT='; rc=$?; echo "LOGS-LEFT=$(ls /tmp/apt-retry.* 2>/dev/null | wc -l)"; exit $rc'
run 'bash -o pipefail -c' "( $(loop foo) )$LEFT" APT_RETRY_ATTEMPTS=abc APT_RETRY_BASE_DELAY=1
stop
check bad-attempts '[ "$RC" = 2 ]' '[ "$(attempts)" = 1 ]' "has \"APT_RETRY_ATTEMPTS must be a positive integer, got 'abc'\"" \
  'has "LOGS-LEFT=0"'

serve index 999
run 'bash -o pipefail -c' "( $(loop foo) )$LEFT" APT_RETRY_BASE_DELAY=-1
stop
check bad-delay '[ "$RC" = 2 ]' '[ "$(attempts)" = 1 ]' "has \"APT_RETRY_BASE_DELAY must be a non-negative integer, got '-1'\"" \
  'has "LOGS-LEFT=0"'

echo "apt-retry-test: $n case(s), $wrong wrong"
[ "$n" -gt 0 ] && [ "$wrong" -eq 0 ]
