#!/usr/bin/env bash
# Assert an image carries NO personal identity or credentials. Every image built
# here must pass (identity and credentials are applied only at container start by
# base/scripts/setup-credentials.sh). Run by scripts/smoke-image.sh and right before
# every local push (Makefile push-* and *-inline-cache, with --secrets).
#
# Checks, each failing with its own reason:
#   1. image history (build args land there) and Config.Env/Labels: the only email
#      allowed is the placeholder (in Env/Labels even a dotless one); no token-shaped
#      string (TOKEN_RE below: GitHub, GitLab, AWS key id, npm, PyPI, Docker Hub,
#      Slack, a PEM or PGP private-key header); no variable whose NAME contains (any
#      case) TOKEN/PASSWORD/PASSWD/PWD/PASSPHRASE/SECRET/_KEY/APIKEY/AUTH/CREDENTIAL/
#      _PAT or ends in _PASS, no variable named in the Makefile's SECRET_VARS (read
#      from ../Makefile; the check dies if it cannot), and no identity variable
#      (GITHUB_USER/GOPRIVATE/GONOPROXY/GONOSUMDB/GIT_USER_*), carrying a value,
#      quoted or not (NAME_EXCLUDE: the shell's PWD/OLDPWD, any file; NAME_ALLOW:
#      benign FILE+NAME pairs; each printed with its reason whenever it is used);
#   2. git, entrypoint BYPASSED (what the image itself carries), as the image user
#      AND as root, from /tmp AND from inside a fresh repo under $HOME (with a
#      github remote, so includeIf gitdir:/onbranch:/hasconfig: includes are
#      evaluated): author/committer identity is the placeholder (image user, both
#      places); no scope (system, global, includes, env) sets a non-placeholder
#      user.name/user.email, signingkey, gpgsign, insteadOf, a credential.* key,
#      core.askPass or an http[.<url>].extraHeader/sslKey/cookieFile;
#   3. as root, in /root and every /home/*: no credential file (.netrc,
#      .git-credentials, gh hosts.yml, a docker config.json with auths, podman/
#      skopeo containers/auth.json (also under XDG_RUNTIME_DIR and /run/user/*),
#      helm registry config.json, terraform credentials.tfrc.json, .vault-token,
#      cargo credentials[.toml], .npmrc with a token, .pypirc, gnupg private keys,
#      git credentials, kube/aws config, a Maven/NuGet/Gradle password, a non-empty
#      GOPRIVATE in go env), nothing in .ssh except config, known_hosts and *.pub,
#      and no /etc/ssh/ssh_host_*_key; in the CONTENTS of small config files (every
#      home to depth 4 minus mise installs, Maven/NuGet package caches, the .NET
#      tool dir, known_hosts and the shipped scripts/; /etc/skel, /etc/profile.d,
#      /etc/environment, /etc/gitconfig): no email but the placeholder, no
#      token-shaped string, no credential/identity assignment (the name rule of 1);
#      no PEM private key in any small text file under /etc or the homes (no
#      exceptions; pruned: mise installs, Maven/NuGet package caches, the .NET tool
#      dir, which only the --secrets / CI Trivy layer scan reads; ~/.cache and
#      ~/go/pkg are scanned); the Go caches hold nothing (a module cache ships
#      third-party test keys, and the scans above skip files >= 64k and binaries):
#      in /root and every /home/*, go/pkg/mod is absent or an empty real directory
#      and .cache/go-build is absent or holds only the two markers `go clean -cache`
#      re-creates (README: <= 4096 B, no key/token header; trim.txt: one line of
#      digits; measured, go 1.27), and the same for the image user's own `go env
#      GOMODCACHE GOCACHE` (asked offline through the entrypoint and bypassing it,
#      each under `timeout` inside the container, PUBLIC_IMAGE_GOENV_TIMEOUT seconds,
#      default 60; a timeout, a failure, or go present in one mode only, fails)
#      when they name other paths; that answer comes from the image's own go, so a
#      hostile image could name other paths, but the default paths above are always
#      checked regardless; root's go env is not asked (root's defaults are
#      the /root paths above, and an image ENV override reaches the image user's go
#      env too), so a cache location set only for root (/root/.config/go/env) is
#      covered only by the --secrets / CI Trivy layer scan;
#      every account in /etc/shadow is locked (! or *), so no runtime password hash
#      was committed into the image;
#   4. a BARE run through the entrypoint (no env, no mounts): placeholder identity,
#      signing off, and a commit works without a TTY.
#   --secrets: additionally a Trivy secret scan of every layer (file CONTENTS,
#      including files deleted in a later layer) and of the image config, with the
#      repo's trivy-secret.yaml; fails if trivy is not on PATH or is not the version
#      pinned as TRIVY_CLI_VERSION in .github/workflows/main.yml (nothing is
#      downloaded). CI runs the same scan in its own Trivy step.
# Each check prints how much it examined, so an empty probe cannot pass silently.
# Usage: scripts/check-public-image.sh [--secrets] IMAGE
set -uo pipefail
# Seconds the image's `go env` may take, per mode (section 3a); 1-3600.
GOENV_TIMEOUT="${PUBLIC_IMAGE_GOENV_TIMEOUT:-60}"
[[ $GOENV_TIMEOUT =~ ^[1-9][0-9]{0,3}$ ]] && [ "$GOENV_TIMEOUT" -le 3600 ] \
  || { echo "ERROR: PUBLIC_IMAGE_GOENV_TIMEOUT must be 1-3600 seconds" >&2; exit 2; }
secrets=0
if [ "${1:-}" = --secrets ]; then secrets=1; shift; fi
img="${1:?usage: $0 [--secrets] IMAGE}"
PLACEHOLDER_EMAIL="user@test.com"
PLACEHOLDER_IDENT="user <$PLACEHOLDER_EMAIL>"
fail=0
bad() { echo "FAIL public-image ($img): $*"; fail=1; }

# Token shapes (one ERE): GitHub, GitLab, AWS access key id, npm, PyPI, Docker Hub,
# Slack, a PEM or PGP ("... PRIVATE KEY BLOCK") private-key header. Used on the
# metadata and the config-file contents.
TOKEN_RE='(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|npm_[A-Za-z0-9]{36}|pypi-[A-Za-z0-9_-]{50,}|dckr_pat_[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----)'
# The repo's own secret names, from the Makefile's SECRET_VARS (read-only parse), so
# the name rule can never drift from what make treats as a secret.
mkfile="$(cd "$(dirname "$0")/.." && pwd)/Makefile"
[ -r "$mkfile" ] || { echo "ERROR: cannot read $mkfile (SECRET_VARS is the list of secret names)" >&2; exit 2; }
sv_lines="$(grep -E '^SECRET_VARS[[:space:]]*:?=' "$mkfile" || true)"
[ "$(grep -c . <<< "$sv_lines" || true)" -eq 1 ] \
  || { echo "ERROR: expected exactly one 'SECRET_VARS :=' line in $mkfile" >&2; exit 2; }
case "$sv_lines" in *\\) echo "ERROR: SECRET_VARS in $mkfile continues on the next line (not parsed)" >&2; exit 2 ;; esac
read -r -a secret_vars <<< "$(sed -E 's/^SECRET_VARS[[:space:]]*:?=[[:space:]]*//; s/#.*//' <<< "$sv_lines")"
[ "${#secret_vars[@]}" -gt 0 ] || { echo "ERROR: SECRET_VARS in $mkfile is empty" >&2; exit 2; }
for v in "${secret_vars[@]}"; do
  [[ $v =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "ERROR: SECRET_VARS entry '$v' in $mkfile is not a variable name" >&2; exit 2; }
done
SECRET_NAMES_RE="$(IFS='|'; echo "${secret_vars[*]}")"
# A credential or identity assignment with a non-empty value, quoted or not; matched
# case-insensitively (grep -i). _PASS only as a whole-word suffix (DB_PASS, not BYPASS).
NAME_RE='(^|[[:space:]";])(export[[:space:]]+)?([A-Za-z0-9_.-]*(TOKEN|PASSWORD|PASSWD|PASSPHRASE|PWD|SECRET|_KEY|APIKEY|AUTH|CREDENTIAL|_PAT)[A-Za-z0-9_.-]*|[A-Za-z0-9_.-]*_PASS|'"$SECRET_NAMES_RE"'|GITHUB_USER|GOPRIVATE|GONOPROXY|GONOSUMDB|GIT_USER_NAME|GIT_USER_EMAIL)=("[^"]|[^[:space:]"])'
# Names excluded wherever they appear, as "NAME|reason" (NAME upper-case): the PWD
# substring rule would otherwise flag the shell's own working-directory variables.
NAME_EXCLUDE=(
  "PWD|the shell's working directory, not a password"
  "OLDPWD|the shell's previous working directory, not a password"
)
# Benign FILE+NAME pairs the name rule flags, as "FILE|NAME|reason" (FILE an exact
# path, NAME upper-case); never matched in history/env/labels (no file there).
# Measured on all four images: SSH_AUTH_SOCK in the shared .bashrc is the only hit.
dev_user="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null | sed -n 's/^DEV_USER=//p' | head -1 || true)"
NAME_ALLOW=(
  "/home/${dev_user:-?no-DEV_USER?}/.bashrc|SSH_AUTH_SOCK|a socket path (the profile's per-container ssh-agent), not a credential"
)

# filter_names KIND: reads NAME (meta) or FILE:NAME (content) lines on stdin, prints
# those not excluded/allowlisted, and reports each excluded/allowed one, with its
# reason, on stderr.
filter_names() {
  local line name file entry hit
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    name="$(tr '[:lower:]' '[:upper:]' <<< "${line##*:}")"; hit=""
    if [[ $line == *:* ]]; then file="${line%:*}"; else file=""; fi
    for entry in "${NAME_EXCLUDE[@]}"; do
      if [ "$name" = "${entry%%|*}" ]; then hit="${entry#*|}"; break; fi
    done
    if [ -z "$hit" ] && [ -n "$file" ]; then
      for entry in "${NAME_ALLOW[@]}"; do
        local efile="${entry%%|*}" rest="${entry#*|}"
        if [ "$file" = "$efile" ] && [ "$name" = "${rest%%|*}" ]; then hit="${rest#*|}"; break; fi
      done
    fi
    if [ -n "$hit" ]; then echo "allowed ($1): $line - $hit" >&2; else echo "$line"; fi
  done
}

docker image inspect "$img" >/dev/null 2>&1 || { echo "ERROR: image not found locally: $img" >&2; exit 2; }

# 1. history + env + labels (stderr kept OUT of the corpus; a failed read is a FAIL)
herr="$(mktemp)"; trap 'rm -f "$herr"' EXIT
hrc=0; hist="$(docker history --no-trunc --format '{{.CreatedBy}}' "$img" 2>"$herr")" || hrc=$?
[ "$hrc" -eq 0 ] || bad "docker history failed (rc=$hrc): $(head -c 300 "$herr")"
erc=0; envlab="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{println}}{{end}}' "$img" 2>"$herr")" || erc=$?
[ "$erc" -eq 0 ] || bad "docker image inspect (env/labels) failed (rc=$erc): $(head -c 300 "$herr")"
nhist="$(grep -c . <<< "$hist" || true)"; nenv="$(grep -c . <<< "$envlab" || true)"
[ "$nhist" -gt 0 ] && [ "$nenv" -gt 0 ] || bad "could not read image history ($nhist lines) or env/labels ($nenv lines)"
meta="$hist"$'\n'"$envlab"
emails="$( { grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' <<< "$meta"
             grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+' <<< "$envlab"; } | sort -u | grep -vxF "$PLACEHOLDER_EMAIL" || true)"
[ -z "$emails" ] || bad "email(s) in image history/env/labels: $(tr '\n' ' ' <<< "$emails")"
if grep -E -- "$TOKEN_RE" <<< "$meta" >/dev/null; then
  bad "a token-shaped string is in image history/env/labels"
fi
names="$(grep -ioE -- "$NAME_RE" <<< "$meta" | sed -E 's/^[[:space:]";]*(export[[:space:]]+)?([^=]+)=.*/\2/' | sort -u | filter_names meta || true)"
[ -z "$names" ] || bad "a secret, token or identity variable has a value in image history/env/labels: $(tr '\n' ' ' <<< "$names")"

# 2. what the image's git carries, entrypoint bypassed, as the image user and as root,
# from /tmp and from a fresh repo under $HOME.
# shellcheck disable=SC2016  # expanded inside the container, on purpose
GITPROBE='T="$(printf "\t")"
  probe() {
    echo "AUTHOR=$(git var GIT_AUTHOR_IDENT 2>&1 | sed -E "s/ [0-9]+ [-+][0-9]{4}$//")"
    echo "COMMITTER=$(git var GIT_COMMITTER_IDENT 2>&1 | sed -E "s/ [0-9]+ [-+][0-9]{4}$//")"
    git config --list --show-origin --includes 2>/dev/null \
      | grep -iE "signingkey|gpgsign|insteadof|credential\.|${T}core\.askpass=|${T}http\.([^=]*\.)?(extraheader|sslkey|cookiefile)=|${T}user\.(name|email)=" \
      | grep -vE "${T}user\.name=user$|${T}user\.email=user@test\.com$" | sed "s/^/CFG=/"
  }
  cd /tmp && probe
  d="$(mktemp -d "$HOME/.git-probe.XXXXXX")" && git init -q "$d" && cd "$d" \
    && git remote add origin https://github.com/probe/probe.git && probe && echo REPO_PROBE=ok
  echo PROBE=ok'
inside="$(docker run --rm --network none --entrypoint bash "$img" -c "$GITPROBE" 2>&1)"
inside_root="$(docker run --rm --network none -u 0 -e HOME=/root --entrypoint bash "$img" -c "$GITPROBE" 2>&1)"
for o in "$inside" "$inside_root"; do
  { grep -qx 'PROBE=ok' <<< "$o" && grep -qx 'REPO_PROBE=ok' <<< "$o"; } \
    || bad "the git probe did not run (from /tmp and from a repo under \$HOME): $(head -2 <<< "$o")"
done
for k in AUTHOR COMMITTER; do
  bad_ident="$(grep "^$k=" <<< "$inside" | grep -vxF "$k=$PLACEHOLDER_IDENT" || true)"
  n_ident="$(grep -c "^$k=" <<< "$inside" || true)"
  { [ "$n_ident" -eq 2 ] && [ -z "$bad_ident" ]; } \
    || bad "git $(tr '[:upper:]' '[:lower:]' <<< "$k") identity is not the placeholder ($n_ident probes): ${bad_ident//$'\n'/; }"
done
cfg="$(grep -h '^CFG=' <<< "$inside"$'\n'"$inside_root" | sort -u || true)"
[ -z "$cfg" ] || bad "image git config sets identity/signing/insteadOf/credentials/headers: ${cfg//$'\n'/; }"

# 3a. where the image user's go puts its caches (GOMODCACHE, GOCACHE), offline, through
# the entrypoint (what run-* sees) and bypassing it (docker exec / CI container steps).
# Paths that differ from the defaults section 3 checks are checked there too (only
# absolute ones are passed on; a relative one is reported here, once).
# The answer comes from the image's own go: a hostile image could name other paths,
# but section 3 always checks the default paths regardless.
# Time limit: every probe in this script runs the image's own binaries (bash, git,
# find, grep, ...), and an image that replaced one with something that never exits
# would hang that probe; this is the one probe that runs a toolchain binary base does
# not ship (go comes from a variant, or from any image), so it alone is bounded, by
# `timeout` INSIDE the container: killing the host-side docker run would leave the
# --rm container running. go's output goes to files, not a pipe, so a grandchild that
# outlives the kill cannot hold the probe open; the probe's bash is PID 1, so its exit
# stops the container and every process left in it. stdout is the answer; stderr
# (e.g. "go: warning: ignoring go.mod in system temp root /tmp") is shown only when go
# fails.
# shellcheck disable=SC2016  # expanded inside the container, on purpose
GOENVPROBE='command -v go >/dev/null 2>&1 || { echo GOENV=absent; exit 0; }
  command -v timeout >/dev/null 2>&1 || { echo "GOENV=failed: no timeout command in the image"; exit 0; }
  so="$(mktemp)" && se="$(mktemp)" || { echo "GOENV=failed: mktemp failed"; exit 0; }
  rc=0; timeout -k 5 "$GOENV_TIMEOUT" go env GOMODCACHE GOCACHE >"$so" 2>"$se" </dev/null || rc=$?
  case "$rc" in
    0) ;;
    124|137) echo "GOENV=failed: timed out after ${GOENV_TIMEOUT}s (rc=$rc)"; exit 0 ;;
    *) echo "GOENV=failed: rc=$rc: $(head -c 200 "$se" | tr "\n" " ")"; exit 0 ;;
  esac
  { IFS= read -r m; IFS= read -r b; } < "$so"
  printf "GOENV_MOD=%s\nGOENV_BUILD=%s\nGOENV=ok\n" "$m" "$b"'
go_mod=""; go_build=""; goenv_runs=""; goenv_seen=""; goenv_st=""
for gmode in entrypoint bypass; do
  grc=0
  if [ "$gmode" = entrypoint ]; then
    gout="$(docker run --rm --network none -w /tmp -e GOENV_TIMEOUT="$GOENV_TIMEOUT" "$img" bash -c "$GOENVPROBE" 2>"$herr")" || grc=$?
  else
    gout="$(docker run --rm --network none -w /tmp -e GOENV_TIMEOUT="$GOENV_TIMEOUT" --entrypoint bash "$img" -c "$GOENVPROBE" 2>"$herr")" || grc=$?
  fi
  gst="$(sed -n 's/^GOENV=//p' <<< "$gout" | head -1)"
  goenv_runs="$goenv_runs${goenv_runs:+,}$gmode:${gst%%[: ]*}"
  goenv_st="$goenv_st${goenv_st:+ }${gst%%[: ]*}"
  case "$gst" in
    absent) ;;
    ok)
      gm="$(sed -n 's/^GOENV_MOD=//p' <<< "$gout")"; gb="$(sed -n 's/^GOENV_BUILD=//p' <<< "$gout")"
      for v in gm gb; do
        if [ -n "${!v}" ] && [ "${!v}" != off ] && [ "${!v:0:1}" != / ]; then
          bad "go env ($gmode) names a cache path that is not absolute: ${!v}"
        fi
      done
      if [ -n "$goenv_seen" ] && { [ "$gm" != "$go_mod" ] || [ "$gb" != "$go_build" ]; }; then
        bad "go env answers differently through the entrypoint and without it (GOMODCACHE $go_mod/$gm, GOCACHE $go_build/$gb)"
      fi
      go_mod="$gm"; go_build="$gb"; goenv_seen=1 ;;
    *) bad "the go env probe ($gmode) failed: ${gst:-no verdict} (docker rc=$grc; stderr: $(head -c 200 "$herr" | tr '\n' ' '))" ;;
  esac
done
case "$goenv_st" in
  "ok absent"|"absent ok") bad "go is found through the entrypoint or without it, not both (${goenv_runs})" ;;
esac
echo "go env probe ($img): ${goenv_runs}; GOMODCACHE=${go_mod:-?} GOCACHE=${go_build:-?}"
# Only absolute paths go on to section 3 (a relative one was reported above).
go_mod_abs=""; go_build_abs=""
[ "${go_mod:0:1}" != / ] || go_mod_abs="$go_mod"
[ "${go_build:0:1}" != / ] || go_build_abs="$go_build"

# 3. credential files in every home, and locked accounts (as root, entrypoint bypassed)
# shellcheck disable=SC2016  # expanded inside the container, on purpose
files="$(docker run --rm --network none -u 0 --entrypoint bash -e TOKEN_RE="$TOKEN_RE" -e NAME_RE="$NAME_RE" -e GO_MODCACHE="$go_mod_abs" -e GO_BUILDCACHE="$go_build_abs" "$img" -c '
  n=0
  for h in /root /home/*; do
    [ -d "$h" ] || continue
    n=$((n+1))
    for f in .netrc .git-credentials .config/git/credentials .config/gh/hosts.yml .pypirc .kube/config .aws/credentials \
             .config/containers/auth.json .config/helm/registry/config.json .terraform.d/credentials.tfrc.json \
             .vault-token .cargo/credentials .cargo/credentials.toml; do
      if [ -e "$h/$f" ]; then echo "FILE=$h/$f"; fi
    done
    [ -f "$h/.m2/settings.xml" ] && grep -E "<password>" "$h/.m2/settings.xml" >/dev/null && echo "FILE=$h/.m2/settings.xml (password)"
    [ -f "$h/.nuget/NuGet/NuGet.Config" ] && grep -iE "password" "$h/.nuget/NuGet/NuGet.Config" >/dev/null && echo "FILE=$h/.nuget/NuGet/NuGet.Config (password)"
    [ -f "$h/.gradle/gradle.properties" ] && grep -iE "(password|token|secret)[[:space:]]*=" "$h/.gradle/gradle.properties" >/dev/null && echo "FILE=$h/.gradle/gradle.properties (credential)"
    [ -f "$h/.config/go/env" ] && grep -E "^(GOPRIVATE|GONOPROXY|GONOSUMDB)=." "$h/.config/go/env" >/dev/null && echo "FILE=$h/.config/go/env (GOPRIVATE)"
    [ -f "$h/.docker/config.json" ] && grep -E "\"auths?\"[[:space:]]*:[[:space:]]*\\{[^}]*[^[:space:]{}]" "$h/.docker/config.json" >/dev/null && echo "FILE=$h/.docker/config.json (auths)"
    [ -f "$h/.npmrc" ] && grep -E "_auth|authToken|_password" "$h/.npmrc" >/dev/null && echo "FILE=$h/.npmrc (token)"
    for f in "$h"/.gnupg/private-keys-v1.d/*; do [ -e "$f" ] && echo "FILE=$f"; done
    for f in "$h"/.ssh/* "$h"/.ssh/.[!.]*; do
      [ -e "$f" ] || continue
      case "${f##*/}" in config|known_hosts|known_hosts.old|*.pub) ;; *) echo "FILE=$f" ;; esac
    done
  done
  for f in "${XDG_RUNTIME_DIR:-/nonexistent}"/containers/auth.json /run/user/*/containers/auth.json /etc/ssh/ssh_host_*_key; do
    if [ -e "$f" ]; then echo "FILE=$f"; fi
  done
  # Contents of small config files: emails, token shapes, credential assignments.
  # Skipped: mise installs, Maven/NuGet package caches and the .NET tool dir (third-
  # party payloads; only the --secrets / CI Trivy layer scan reads them), known_hosts
  # and the shipped scripts/. ~/.cache and ~/go/pkg ARE scanned (depth 4 from a root).
  # ~/.config/go and ~/go/bin stay scanned (go/bin binaries exceed -size).
  c=0; ch=0
  while IFS= read -r -d "" f; do
    c=$((c+1))
    case "$f" in /root/*|/home/*) ch=$((ch+1)) ;; esac
    grep -HoE "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}" "$f" 2>/dev/null | grep -v ":user@test\.com$" | sed "s/^/CONTENT=email /"
    grep -lE -- "$TOKEN_RE" "$f" 2>/dev/null | sed "s/^/CONTENT=token-shaped /"
    grep -HoiE -- "$NAME_RE" "$f" 2>/dev/null \
      | sed -E "s/^([^:]*):[[:space:]\";]*(export[[:space:]]+)?([^=]+)=.*/CONTENT=credential-assignment \\1:\\3/"
  done < <(find /root /home /etc/skel /etc/profile.d -maxdepth 4 -type f -size -64k \
             -not -path "*/.local/share/mise/*" -not -path "*/.m2/repository/*" \
             -not -path "*/.nuget/packages/*" -not -path "*/.dotnet/*" -not -path "*/.ssh/known_hosts*" -not -path "/home/*/scripts/*" -print0 2>/dev/null
           for f in /etc/environment /etc/gitconfig; do [ -f "$f" ] && printf "%s\0" "$f"; done)
  echo "CONTENT_FILES=$c CONTENT_HOME_FILES=$ch"
  # PEM private keys: every small TEXT file under /etc and the homes (-I skips binaries
  # such as mise, which embeds the header string). Pruned, so covered only by the
  # --secrets / CI Trivy layer scan: mise installs, Maven/NuGet package caches, the
  # .NET tool dir. ~/.cache and ~/go/pkg (Go caches included) ARE scanned.
  p=0
  while IFS= read -r -d "" f; do
    p=$((p+1))
    grep -lIE -e "-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----" "$f" 2>/dev/null | sed "s/^/PEM=/"
  done < <(find /etc /root /home \( -path "*/.local/share/mise" -o -path "*/.m2/repository" \
             -o -path "*/.nuget/packages" -o -path "*/.dotnet" \) -prune -o -type f -size -64k -print0 2>/dev/null)
  echo "PEM_FILES=$p"
  # The Go caches must hold nothing: the scans above skip files >= 64k, binaries and
  # (content scan) anything below depth 4, and a module cache ships third-party test
  # keys. Checked: go/pkg/mod and .cache/go-build in /root and every /home/*, plus the
  # image user GOMODCACHE/GOCACHE (GO_MODCACHE/GO_BUILDCACHE, from section 3a) when
  # they differ. A symlink or a non-directory is reported (a link to a populated tree
  # would read as empty). A build cache may keep the two markers `go clean -cache`
  # writes back: README (a regular file <= 4096 B with no key or token header) and
  # trim.txt (one line of digits, <= 21 B). Names are compared as exact strings, never
  # as patterns; a failed find or mktemp is reported, never read as empty.
  g=0; gp=0; gx=0
  gt="$(mktemp)" && ge="$(mktemp)" || echo "GOCACHE_ERR=mktemp failed"
  gcheck() {  # gcheck mod|build DIR
    local role="$1" d="$2" m e k=0 first="" grc
    if [ -L "$d" ]; then gp=$((gp+1)); echo "GOCACHE=$d (a symlink)"; return 0; fi
    [ -e "$d" ] || return 0
    gp=$((gp+1))
    if [ ! -d "$d" ]; then echo "GOCACHE=$d (not a directory)"; return 0; fi
    if [ "$role" = build ]; then
      for m in README trim.txt; do
        [ -e "$d/$m" ] || [ -L "$d/$m" ] || continue
        if [ -L "$d/$m" ] || [ ! -f "$d/$m" ] || [ "$(stat -c %s "$d/$m")" -gt 4096 ]; then
          echo "GOCACHE=$d/$m (a go marker that is not a small regular file)"; continue
        fi
        if [ "$m" = trim.txt ]; then
          if [ "$(stat -c %s "$d/$m")" -gt 21 ] || [ "$(wc -l < "$d/$m")" -gt 1 ] || ! [[ "$(cat "$d/$m")" =~ ^[0-9]+$ ]]; then
            echo "GOCACHE=$d/$m (a go marker that is not one line of digits)"
          fi
        else
          grc=0; grep -qE -- "$TOKEN_RE" "$d/$m" || grc=$?
          case "$grc" in
            0) echo "GOCACHE=$d/$m (a go marker holding a private-key or token header)" ;;
            1) ;;
            *) echo "GOCACHE_ERR=$d/$m (grep rc=$grc)" ;;
          esac
        fi
      done
    fi
    if ! find "$d" -mindepth 1 -print0 > "$gt" 2> "$ge"; then
      echo "GOCACHE_ERR=$d (find failed: $(head -c 200 "$ge" | tr "\n" " "))"; return 0
    fi
    while IFS= read -r -d "" e; do
      if [ "$role" = build ] && { [ "$e" = "$d/README" ] || [ "$e" = "$d/trim.txt" ]; }; then continue; fi
      k=$((k+1)); [ -n "$first" ] || first="$e"
    done < "$gt"
    if [ "$k" -ne 0 ]; then echo "GOCACHE=$d ($k entries, e.g. $first)"; fi
  }
  gseen=""
  for h in /root /home/*; do
    [ -d "$h" ] || continue
    g=$((g+2))
    gcheck mod "$h/go/pkg/mod"; gcheck build "$h/.cache/go-build"
    gseen="$gseen|$h/go/pkg/mod|$h/.cache/go-build|"
  done
  for x in "mod:${GO_MODCACHE:-}" "build:${GO_BUILDCACHE:-}"; do
    r="${x%%:*}"; d="${x#*:}"
    case "$d" in /*) ;; *) continue ;; esac  # only absolute paths are passed (3a reports others)
    case "$gseen" in *"|$d|"*) continue ;; esac
    gx=$((gx+1)); gseen="$gseen|$d|"
    gcheck "$r" "$d"
  done
  rm -f "$gt" "$ge"
  echo "GOCACHE_PATHS=$g GOCACHE_PRESENT=$gp GOENV_EXTRA=$gx"
  awk -F: "\$2 !~ /^[!*]/ {print \"SHADOW=\" \$1}" /etc/shadow
  echo "HOMES=$n SHADOW_LINES=$(grep -c . /etc/shadow)"' 2>&1)"
homes="$(sed -n 's/^HOMES=\([0-9]*\) .*/\1/p' <<< "$files")"
shl="$(sed -n 's/.* SHADOW_LINES=\([0-9]*\)$/\1/p' <<< "$files")"
{ [ "${homes:-0}" -ge 2 ] && [ "${shl:-0}" -ge 1 ]; } || bad "the root file probe did not run (homes=${homes:-?}, shadow lines=${shl:-?}): $(head -3 <<< "$files")"
f="$(grep '^FILE=' <<< "$files" || true)"
[ -z "$f" ] || bad "credential files baked into the image: ${f//$'\n'/ }"
s="$(sed -n 's/^SHADOW=//p' <<< "$files")"
[ -z "$s" ] || bad "account(s) with a usable password hash (not locked): ${s//$'\n'/ }"
# Floor per root: /etc/skel + /etc/profile.d alone (7 files) must not satisfy it.
# Measured 2026-12-14 in /root + /home: base 11, java 12, go 12, dotnet 13 (18-20 in
# all, 7 of them in /etc); 8 leaves a margin of 3 below the smallest.
CONTENT_HOME_MIN=8
cf="$(sed -n 's/^CONTENT_FILES=\([0-9]*\) .*/\1/p' <<< "$files")"
cfh="$(sed -n 's/^CONTENT_FILES=[0-9]* CONTENT_HOME_FILES=\([0-9]*\)$/\1/p' <<< "$files")"
echo "content scan ($img): ${cf:-?} files, ${cfh:-?} of them in /root + /home (floor $CONTENT_HOME_MIN), $(( ${cf:-0} - ${cfh:-0} )) in /etc"
[ "${cfh:-0}" -ge "$CONTENT_HOME_MIN" ] || bad "the config-file content scan examined too few files in the homes (${cfh:-?} < $CONTENT_HOME_MIN; ${cf:-?} in all)"
assign="$(sed -n 's/^CONTENT=credential-assignment //p' <<< "$files" | sort -u | filter_names content || true)"
c="$( { grep '^CONTENT=' <<< "$files" | grep -v '^CONTENT=credential-assignment ' | sed 's/^CONTENT=//'
        grep . <<< "$assign" | sed 's/^/credential-assignment /'; } || true)"
[ -z "$c" ] || bad "identity or credentials in config file contents: ${c//$'\n'/; }"
pf="$(sed -n 's/^PEM_FILES=//p' <<< "$files")"
[ "${pf:-0}" -ge 50 ] || bad "the PEM private-key scan examined too few files (${pf:-?})"
pem="$(sed -n 's/^PEM=//p' <<< "$files")"
[ -z "$pem" ] || bad "PEM private key(s) in the image: ${pem//$'\n'/ }"
gpaths="$(sed -n 's/^GOCACHE_PATHS=\([0-9]*\) .*/\1/p' <<< "$files")"
gpres="$(sed -n 's/^GOCACHE_PATHS=[0-9]* GOCACHE_PRESENT=\([0-9]*\) .*/\1/p' <<< "$files")"
gpx="$(sed -n 's/^GOCACHE_PATHS=.* GOENV_EXTRA=\([0-9]*\)$/\1/p' <<< "$files")"
echo "go cache check ($img): ${gpaths:-?} default path(s) checked (go/pkg/mod and .cache/go-build in /root and every /home/*) + ${gpx:-?} from go env, ${gpres:-?} present"
[ "${gpaths:-0}" -ge 4 ] || bad "the Go cache check examined too few paths (${gpaths:-?} < 4: two per home, at least /root and one /home/*)"
gerr="$(sed -n 's/^GOCACHE_ERR=//p' <<< "$files")"
[ -z "$gerr" ] || bad "the Go cache check could not read a cache (an unreadable cache is not an empty one): ${gerr//$'\n'/; }"
gc="$(sed -n 's/^GOCACHE=//p' <<< "$files")"
[ -z "$gc" ] || bad "Go module/build cache content in the image (the PEM and content scans skip large and deep files there): ${gc//$'\n'/; }"

# 4. bare run through the real entrypoint
bare="$(docker run --rm --network none -w /tmp "$img" bash -c '
  git init -q /tmp/r && cd /tmp/r && git commit -q --allow-empty -m t </dev/null && echo COMMIT=ok
  echo "IDENT=$(git log -1 --format="%an <%ae>")"
  echo "GPGSIGN=$(git config --get commit.gpgsign || echo unset)"' 2>/dev/null)"
grep -qx 'COMMIT=ok' <<< "$bare" || bad "a git commit without a TTY failed in a bare run"
grep -qxF "IDENT=$PLACEHOLDER_IDENT" <<< "$bare" || bad "bare-run commit identity is not the placeholder: $(grep '^IDENT=' <<< "$bare")"
grep -qx 'GPGSIGN=unset' <<< "$bare" || bad "commit signing is on in a bare run: $(grep '^GPGSIGN=' <<< "$bare")"

# --secrets: Trivy (the version CI pins) over every layer's file contents + the config
scanned="history=$nhist env/labels=$nenv homes=${homes:-?} config-files=${cf:-?}(homes ${cfh:-?}) pem-files=${pf:-?} go-cache-paths=${gpaths:-?}+${gpx:-?} shadow=${shl:-?}"
if [ "$secrets" -eq 1 ]; then
  cfgdir="$(cd "$(dirname "$0")/.." && pwd)"
  wf="$cfgdir/.github/workflows/main.yml"
  want="$(sed -nE 's/^[[:space:]]+TRIVY_CLI_VERSION:[[:space:]]*v?([0-9][0-9.]*)[[:space:]]*(#.*)?$/\1/p' "$wf" 2>/dev/null | head -1 || true)"
  have=""
  if command -v trivy >/dev/null 2>&1; then
    have="$(trivy --version 2>/dev/null | sed -nE 's/^Version:[[:space:]]*v?([0-9][0-9.]*).*/\1/p' | head -1 || true)"
  fi
  if [ -z "$want" ]; then
    bad "--secrets: could not read the pinned TRIVY_CLI_VERSION from $wf"
  elif ! command -v trivy >/dev/null 2>&1; then
    bad "--secrets needs trivy $want on PATH (TRIVY_CLI_VERSION in $wf; or run the push from CI)"
  elif [ "$have" != "$want" ]; then
    bad "--secrets: trivy on PATH is version ${have:-unknown}, but TRIVY_CLI_VERSION pins $want ($wf); install $want (nothing is downloaded here)"
  elif ! trivy image --quiet --scanners secret --image-config-scanners secret --secret-config "$cfgdir/trivy-secret.yaml" --exit-code 1 "$img"; then
    bad "trivy found secrets in the image layers or config (see above)"
  else
    scanned="$scanned trivy-secret=clean(v$have)"
  fi
fi

if [ "$fail" -ne 0 ]; then echo "PUBLIC-IMAGE: FAIL ($img)"; exit 1; fi
echo "PUBLIC-IMAGE: PASS ($img; $scanned): none of the checked identity/credential forms found (history, env, labels, git config as user and root from /tmp and a repo under \$HOME, listed credential files, config file contents, PEM private keys, Go module/build caches empty); accounts locked; bare run = placeholder, signing off, commit works"
