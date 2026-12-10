#!/usr/bin/env bash
# Assert an image carries NO personal identity or credentials. Every image built
# here must pass (identity and credentials are applied only at container start by
# base/scripts/setup-credentials.sh). Run by scripts/smoke-image.sh and right before
# every local push (Makefile push-* and *-inline-cache, with --secrets).
#
# Checks, each failing with its own reason:
#   1. image history (build args land there) and Config.Env/Labels: the only email
#      allowed is the placeholder (in Env/Labels even a dotless one); no token-shaped
#      string (ghp_/gho_/github_pat_/glpat-); no *TOKEN/*PASSWORD/*SECRET/secret or
#      identity variable (incl. GOPRIVATE/GONOPROXY/GONOSUMDB/GITHUB_USER) carrying
#      a value, quoted or not;
#   2. git, entrypoint BYPASSED (what the image itself carries), as the image user
#      AND as root: author/committer identity is the placeholder (image user); no
#      scope (system, global, includes) sets a non-placeholder user.name/user.email,
#      signingkey, gpgsign, insteadOf or a credential helper;
#   3. as root, in /root and every /home/*: no credential file (.netrc,
#      .git-credentials, gh hosts.yml, a docker config.json with auths, .npmrc with
#      a token, .pypirc, gnupg private keys, git credentials, kube/aws config,
#      a Maven/NuGet/Gradle password, a non-empty GOPRIVATE in go env) and nothing
#      in .ssh except config, known_hosts and *.pub; in the CONTENTS of small
#      config files (every home to depth 3, toolchain/cache trees excluded,
#      /etc/skel, /etc/profile.d, /etc/environment, /etc/gitconfig): no email but
#      the placeholder, no token-shaped string, no *TOKEN/*PASSWORD/*SECRET or
#      GOPRIVATE assignment with a value; every account in /etc/shadow is locked
#      (! or *), so no runtime password hash was committed into the image;
#   4. a BARE run through the entrypoint (no env, no mounts): placeholder identity,
#      signing off, and a commit works without a TTY.
#   --secrets: additionally a Trivy secret scan of every layer (file CONTENTS,
#      including files deleted in a later layer), with the repo's trivy-secret.yaml;
#      fails if trivy is not installed. CI runs the same scan in its own Trivy step.
# Each check prints how much it examined, so an empty probe cannot pass silently.
# Usage: scripts/check-public-image.sh [--secrets] IMAGE
set -uo pipefail
secrets=0
if [ "${1:-}" = --secrets ]; then secrets=1; shift; fi
img="${1:?usage: $0 [--secrets] IMAGE}"
PLACEHOLDER_EMAIL="user@test.com"
PLACEHOLDER_IDENT="user <$PLACEHOLDER_EMAIL>"
fail=0
bad() { echo "FAIL public-image ($img): $*"; fail=1; }

docker image inspect "$img" >/dev/null 2>&1 || { echo "ERROR: image not found locally: $img" >&2; exit 2; }

# 1. history + env + labels
hist="$(docker history --no-trunc --format '{{.CreatedBy}}' "$img" 2>&1)"
envlab="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{println}}{{end}}' "$img" 2>&1)"
nhist="$(grep -c . <<< "$hist" || true)"; nenv="$(grep -c . <<< "$envlab" || true)"
[ "$nhist" -gt 0 ] && [ "$nenv" -gt 0 ] || bad "could not read image history ($nhist lines) or env/labels ($nenv lines)"
meta="$hist"$'\n'"$envlab"
emails="$( { grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' <<< "$meta"
             grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+' <<< "$envlab"; } | sort -u | grep -vxF "$PLACEHOLDER_EMAIL" || true)"
[ -z "$emails" ] || bad "email(s) in image history/env/labels: $(tr '\n' ' ' <<< "$emails")"
if grep -E '(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,})' <<< "$meta" >/dev/null; then
  bad "a token-shaped string is in image history/env/labels"
fi
if grep -E '(^|[[:space:]])(GITHUB_PAT|GPG_PASSPHRASE|USER_PWD|ROOT_PWD|GIT_USER_NAME|GIT_USER_EMAIL|GPG_SIGNING_KEY|GOPRIVATE|GONOPROXY|GONOSUMDB|GITHUB_USER|[A-Z0-9_]*(TOKEN|PASSWORD|PASSWD|SECRET))=("[^"]|[^[:space:]"])' <<< "$meta" >/dev/null; then
  bad "a secret, token or identity variable has a value in image history/env/labels"
fi

# 2. what the image's git carries, entrypoint bypassed, as the image user and as root
# shellcheck disable=SC2016  # expanded inside the container, on purpose
GITPROBE='cd /tmp
  echo "AUTHOR=$(git var GIT_AUTHOR_IDENT 2>&1 | sed -E "s/ [0-9]+ [-+][0-9]{4}$//")"
  echo "COMMITTER=$(git var GIT_COMMITTER_IDENT 2>&1 | sed -E "s/ [0-9]+ [-+][0-9]{4}$//")"
  git config --list --show-origin --includes 2>/dev/null | grep -iE "signingkey|gpgsign|insteadof|credential\.|	user\.(name|email)=" \
    | grep -vE "	user\.name=user$|	user\.email=user@test\.com$" | sed "s/^/CFG=/"
  echo PROBE=ok'
inside="$(docker run --rm --network none --entrypoint bash "$img" -c "$GITPROBE" 2>&1)"
inside_root="$(docker run --rm --network none -u 0 -e HOME=/root --entrypoint bash "$img" -c "$GITPROBE" 2>&1)"
for o in "$inside" "$inside_root"; do grep -qx 'PROBE=ok' <<< "$o" || bad "the git probe did not run: $(head -2 <<< "$o")"; done
grep -qxF "AUTHOR=$PLACEHOLDER_IDENT" <<< "$inside" || bad "git author identity is not the placeholder: $(grep '^AUTHOR=' <<< "$inside")"
grep -qxF "COMMITTER=$PLACEHOLDER_IDENT" <<< "$inside" || bad "git committer identity is not the placeholder: $(grep '^COMMITTER=' <<< "$inside")"
cfg="$(grep -h '^CFG=' <<< "$inside"$'\n'"$inside_root" | sort -u || true)"
[ -z "$cfg" ] || bad "image git config sets identity/signing/insteadOf/credentials: ${cfg//$'\n'/; }"

# 3. credential files in every home, and locked accounts (as root, entrypoint bypassed)
files="$(docker run --rm --network none -u 0 --entrypoint bash "$img" -c '
  n=0
  for h in /root /home/*; do
    [ -d "$h" ] || continue
    n=$((n+1))
    for f in .netrc .git-credentials .config/git/credentials .config/gh/hosts.yml .pypirc .kube/config .aws/credentials; do [ -e "$h/$f" ] && echo "FILE=$h/$f"; done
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
  # Contents of small config files: emails, token shapes, credential assignments.
  c=0
  while IFS= read -r -d "" f; do
    c=$((c+1))
    grep -HoE "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}" "$f" 2>/dev/null | grep -v ":user@test\.com$" | sed "s/^/CONTENT=email /"
    grep -lE "(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,})" "$f" 2>/dev/null | sed "s/^/CONTENT=token-shaped /"
    grep -lE "(^|[[:space:]])(export[[:space:]]+)?(GOPRIVATE|GONOPROXY|GONOSUMDB|GITHUB_PAT|GITHUB_USER|[A-Z0-9_]*(TOKEN|PASSWORD|PASSWD|SECRET))=(\"[^\"]|[^[:space:]\"])" "$f" 2>/dev/null | sed "s/^/CONTENT=credential-assignment /"
  done < <(find /root /home /etc/skel /etc/profile.d -maxdepth 4 -type f -size -64k \
             -not -path "*/.local/*" -not -path "*/.cache/*" -not -path "*/go/*" -not -path "*/.m2/repository/*" \
             -not -path "*/.nuget/packages/*" -not -path "*/.dotnet/*" -not -path "*/.ssh/known_hosts*" -not -path "/home/*/scripts/*" -print0 2>/dev/null
           for f in /etc/environment /etc/gitconfig; do [ -f "$f" ] && printf "%s\0" "$f"; done)
  echo "CONTENT_FILES=$c"
  awk -F: "\$2 !~ /^[!*]/ {print \"SHADOW=\" \$1}" /etc/shadow
  echo "HOMES=$n SHADOW_LINES=$(grep -c . /etc/shadow)"' 2>&1)"
homes="$(sed -n 's/^HOMES=\([0-9]*\) .*/\1/p' <<< "$files")"
shl="$(sed -n 's/.* SHADOW_LINES=\([0-9]*\)$/\1/p' <<< "$files")"
{ [ "${homes:-0}" -ge 2 ] && [ "${shl:-0}" -ge 1 ]; } || bad "the root file probe did not run (homes=${homes:-?}, shadow lines=${shl:-?}): $(head -3 <<< "$files")"
f="$(grep '^FILE=' <<< "$files" || true)"
[ -z "$f" ] || bad "credential files baked into the image: ${f//$'\n'/ }"
s="$(sed -n 's/^SHADOW=//p' <<< "$files")"
[ -z "$s" ] || bad "account(s) with a usable password hash (not locked): ${s//$'\n'/ }"
cf="$(sed -n 's/^CONTENT_FILES=//p' <<< "$files")"
[ "${cf:-0}" -ge 5 ] || bad "the config-file content scan examined too few files (${cf:-?})"
c="$(grep '^CONTENT=' <<< "$files" | sed 's/^CONTENT=//' || true)"
[ -z "$c" ] || bad "identity or credentials in config file contents: ${c//$'\n'/; }"

# 4. bare run through the real entrypoint
bare="$(docker run --rm --network none -w /tmp "$img" bash -c '
  git init -q /tmp/r && cd /tmp/r && git commit -q --allow-empty -m t </dev/null && echo COMMIT=ok
  echo "IDENT=$(git log -1 --format="%an <%ae>")"
  echo "GPGSIGN=$(git config --get commit.gpgsign || echo unset)"' 2>/dev/null)"
grep -qx 'COMMIT=ok' <<< "$bare" || bad "a git commit without a TTY failed in a bare run"
grep -qxF "IDENT=$PLACEHOLDER_IDENT" <<< "$bare" || bad "bare-run commit identity is not the placeholder: $(grep '^IDENT=' <<< "$bare")"
grep -qx 'GPGSIGN=unset' <<< "$bare" || bad "commit signing is on in a bare run: $(grep '^GPGSIGN=' <<< "$bare")"

# --secrets: Trivy over every layer's file contents
scanned="history=$nhist env/labels=$nenv homes=${homes:-?} config-files=${cf:-?} shadow=${shl:-?}"
if [ "$secrets" -eq 1 ]; then
  cfgdir="$(cd "$(dirname "$0")/.." && pwd)"
  if ! command -v trivy >/dev/null 2>&1; then
    bad "--secrets needs trivy on PATH (mise install trivy, or run the push from CI)"
  elif ! trivy image --quiet --scanners secret --secret-config "$cfgdir/trivy-secret.yaml" --exit-code 1 "$img"; then
    bad "trivy found secrets in the image layers (see above)"
  else
    scanned="$scanned trivy-secret=clean"
  fi
fi

if [ "$fail" -ne 0 ]; then echo "PUBLIC-IMAGE: FAIL ($img)"; exit 1; fi
echo "PUBLIC-IMAGE: PASS ($img; $scanned): none of the checked identity/credential forms found (history, env, labels, git config as user and root, listed credential files, config file contents); accounts locked; bare run = placeholder, signing off, commit works"
