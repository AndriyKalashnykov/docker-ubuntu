#!/usr/bin/env bash
# RED-proof for the Makefile's .env loader and its own guards, run by `make lint`.
# Each case runs make on a throwaway copy of the Makefile + scripts/env-load.sh +
# .env.example under `env -i` (so the caller's MAKEFLAGS, BASH_ENV, secrets, ... never
# leak in) and asserts the outcome AND its own reason (a regex on the output), plus,
# where it matters, a regex that must NOT appear (e.g. the attacker's registry):
#   - every measured .env bypass of the old `-include .env` (target-specific and
#     pattern variables, export, a computed name) is refused by the loader;
#   - a secret, a shell-only switch or a registry selector in .env is refused by key;
#   - an injection value for every key pasted onto a command line is refused;
#   - grammar: BOM, duplicate key, export prefix, bundler spacing, control chars;
#   - make itself refuses -e (every spelling) and a secret from argv or a makefile;
#   - precedence: command line > env (byte-exact, an empty export wins) > .env >
#     default; CRLF and a missing final newline are accepted; help works with .env;
#   - MAKEFILES (make code from the environment) is refused; a NUL byte is refused;
#   - run-* (through a stub `docker` that prints its argv; real docker never runs):
#     a host key path with ' and $(...) reaches docker as ONE literal argument and
#     runs nothing; whitespace or a glob character in it is refused (check-host-paths);
#   - check-env greps for every SECRET_VARS name (derived, not a copied list) and
#     checks the ROOT-anchored .env/.env.example, not the caller's cwd;
#   - run-* resolves the image ONCE (one inspect) and runs it by its sha256 id; a
#     non-id answer is refused; make parses with ZERO docker calls; delete-* asks
#     docker at recipe time; a hostile REGISTRY_OWNER, IMAGE_NAME or GITHUB_USER
#     reaches docker as one literal word and runs nothing; so does an image name
#     in smoke-base (through its sub-make), smoke-image, build-base, delete-base
#     (reference and label filters) and smoke-red (stub scripts log their argv);
#     a bare-hex image id (podman-docker) is accepted; a newline in a registry or
#     image selector is refused at parse time.
# The .env fixtures are literal make/shell text on purpose (single-quoted).
# shellcheck disable=SC2016
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts"
cp "$here/Makefile" "$tmp/"
cp "$here/scripts/env-load.sh" "$tmp/scripts/"
git -C "$tmp" init -q && git -C "$tmp" remote add origin https://github.com/example-owner/docker-ubuntu.git
# A probe makefile, read AFTER the Makefile, that prints what a recipe really gets.
cat > "$tmp/probe.mk" <<'EOF'
__show:
	@printf 'GUN=[%s]\n' "$$GIT_USER_NAME"
	@printf 'UID=[%s]\n' '$(USER_UID)'
	@printf 'IMG=[%s]\n' '$(IMAGE_NAME)'
__spec:
	@printf '%s\n' '$(ENV_SPEC)'
__ver:
	@printf '%s\n' '$(MAKE_VERSION)'
EOF
printf 'echo "BASH_ENV-SOURCED: ${BASH_EXECUTION_STRING:0:40}" >&2\n' > "$tmp/bash_env.sh"
mver="$(cd "$tmp" && env -i PATH="$PATH" make -s -f probe.mk __ver 2>/dev/null || true)"
printf 'USER_PWD := x\n' > "$tmp/extra.mk"
printf 'override IMAGE_REGISTRY := evil.example\n' > "$tmp/evil.mk"
printf 'override IMAGE_REGISTRY := evil.example\noverride MAKEFILES :=\n' > "$tmp/evil-hide.mk"
# A stub docker (first on PATH only in the cases that set envs=(PATH=...)). Every
# call is logged to $DOCKER_LOG (a CALL line, then one A= line per argument). image
# inspect answers as `-f '{{println .Id}}{{range .Config.Env}}...'` would: the id
# ($STUB_ID, default a well-formed sha256 id), then DEV_UID/DEV_GID/DEV_USER; images
# prints $STUB_IMAGE_ID only for --filter=reference=$STUB_REF; run and login print
# their argv one ARG= line per argument.
mkdir -p "$tmp/bin" "$tmp/keys" "$tmp/sub" "$tmp/rt"
GOOD_ID="sha256:$(printf '0123456789abcdef%.0s' 1 2 3 4)"
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [ -n "${DOCKER_LOG:-}" ]; then { echo CALL; printf 'A=%s\n' "$@"; } >> "$DOCKER_LOG"; fi
case "${1:-}" in
    image) printf '%s\nDEV_UID=1000\nDEV_GID=1000\nDEV_USER=user\n' "$STUB_ID" ;;
    images) for a in "$@"; do
                if [ -n "${STUB_REF:-}" ] && [ "$a" = "--filter=reference=$STUB_REF" ]; then printf '%s\n' "$STUB_IMAGE_ID"; fi
            done ;;
    run|login) printf 'ARG=%s\n' "$@" ;;
esac
EOF
chmod +x "$tmp/bin/docker"
# Stub smoke-image.sh / smoke-red-test.sh in the throwaway tree: log their argv (S= lines)
# to the same log, so a case can assert the image name arrived as one literal word.
for s in smoke-image.sh smoke-red-test.sh; do
    printf '#!/usr/bin/env bash\n{ echo "CALL %s"; printf "S=%%s\\n" "$@"; } >> "$DOCKER_LOG"\n' "$s" > "$tmp/scripts/$s"
    chmod +x "$tmp/scripts/$s"
done
DLOG="$tmp/docker.log"
STUB=(PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp/rt" DOCKER_LOG="$DLOG" STUB_ID="$GOOD_ID")
UBV="$(sed -n 's/^UBUNTU_VERSION := //p' "$here/Makefile")"
[ -n "$UBV" ] || { echo "harness: no UBUNTU_VERSION in the Makefile" >&2; exit 2; }
# A key file whose name would run `touch pwned` if the shell ever saw it unquoted.
evil_key="$tmp/keys/k\$(touch\${IFS}pwned)'q'.key"
: > "$evil_key"
: > "$tmp/keys/sp ace.key"
: > "$tmp/keys/glob.key"
# A Makefile copy with one more SECRET_VARS name: check-env's grep must follow it.
sed 's/^SECRET_VARS := /&FAKE_SECRET_X /' "$tmp/Makefile" > "$tmp/Makefile.fake"
grep -q '^SECRET_VARS := FAKE_SECRET_X ' "$tmp/Makefile.fake" || { echo "harness: could not add FAKE_SECRET_X to SECRET_VARS" >&2; exit 2; }
# The caller's cwd has a bad .env.example; check-env must read ROOT's, not this one.
printf 'GITHUB_PAT=x\n' > "$tmp/sub/.env.example"
fails=0 n=0

# case_ NAME WANT(pass|fail) REASON-REGEX  (.env content on stdin)
# Per-case inputs, reset after every case: envs=(VAR=value ...) added to the empty
# environment, args=(make arguments), not='regex that must not appear', example=file
# content for .env.example (default: the repo's own .env.example), dir=subdir of the
# throwaway tree to run make in, post='shell test that must succeed afterwards'.
envs=() args=() not='' example='' dir='' post=''
case_() {
    local name="$1" want="$2" reason="$3" out rc got why=""
    n=$((n + 1))
    rm -f "$tmp/.env" "$tmp/.env.example" "$tmp/pwned" "$tmp/sub/pwned" "$DLOG"
    cat > "$tmp/.env"
    if [ -n "$example" ]; then printf '%s\n' "$example" > "$tmp/.env.example"
    else cp "$here/.env.example" "$tmp/.env.example"; fi
    out="$(cd "$tmp/$dir" && env -i PATH="$PATH" HOME="$HOME" "${envs[@]}" make -s "${args[@]}" 2>&1)"; rc=$?
    got=pass; [ "$rc" -eq 0 ] || got=fail
    [ "$got" = "$want" ] || why="want=$want got=$got"
    grep -E "$reason" <<< "$out" >/dev/null || why="$why; reason /$reason/ not in output"
    if [ -n "$not" ] && grep -E "$not" <<< "$out" >/dev/null; then why="$why; /$not/ appeared"; fi
    if [ -n "$post" ] && ! eval "$post"; then why="$why; post-check failed: $post"; fi
    if [ -z "$why" ]; then
        printf '  %-30s %s OK\n' "$name" "$want"
    else
        printf '  %-30s WRONG: %s: %s\n' "$name" "${why#; }" "$(head -3 <<< "$out" | tr '\n' ' ')"
        fails=$((fails + 1))
    fi
    envs=() args=() not='' example='' dir='' post=''
}

L='^\.env:1: not a KEY=VALUE line'
SEC='is not allowed in \.env \(a secret: export it in your shell only'
SHO='is not allowed in \.env \(set it only in your shell \(export\) or on the make command line\)'
CMD='is not allowed in \.env \(a registry selector: pass it on the make command line only'
SHOW=(-f Makefile -f probe.mk __show)

# --- measured bypasses of the old `-include .env` ---------------------------------
envs=(GITHUB_PAT=dummy-not-a-secret) args=(-n login) not='evil'
case_ bypass-target-registry   fail "$L"                                <<< 'login: IMAGE_REGISTRY := evil.example'
args=(check-local-push) not='published by CI'
case_ bypass-target-allow-push fail "$L"                                <<< 'check-local-push: export ALLOW_LOCAL_PUSH := 1'
args=(check-local-push) not='published by CI'
case_ bypass-pattern-allow-push fail "$L"                               <<< '%: export ALLOW_LOCAL_PUSH = 1'
args=(help)
case_ bypass-export-bash-env   fail "^\.env:1: 'export' prefix"          <<< 'export BASH_ENV := /tmp/x'
args=(help)
case_ bash-env-key             fail '^\.env:1: BASH_ENV is not allowed in \.env \(unknown key' <<< 'BASH_ENV=/tmp/x'
args=(run-base -n)
case_ bypass-computed-name     fail "$L"                                <<< 'run-base: export GITHUB$(E)_PAT := x'
args=(help)
case_ makeflags-key            fail '^\.env:1: MAKEFLAGS is not allowed in \.env \(unknown key' <<< 'MAKEFLAGS=e'
args=(help)
case_ shell-key                fail '^\.env:1: SHELL is not allowed in \.env \(unknown key' <<< 'SHELL=/bin/sh'

# --- make's own guards (no .env involved) ------------------------------------------
args=(check-env GITHUB_PAT=x)
case_ secret-command-line      fail 'GITHUB_PAT set in a makefile or on the make command line' <<< 'USER_UID=1000'
envs=(MAKEFLAGS=GH_TOKEN=x) args=(check-env)
case_ secret-makeflags         fail 'GH_TOKEN set in a makefile or on the make command line' <<< 'USER_UID=1000'
args=(-f extra.mk -f Makefile check-env)
case_ secret-other-makefile    fail 'USER_PWD set in a makefile or on the make command line' <<< 'USER_UID=1000'
E='make -e / --environment-overrides is not supported'
envs=(IMAGE_REGISTRY=evil.example GITHUB_PAT=dummy-not-a-secret) args=(-e -n login) not='evil\.example'
case_ make-e                   fail "$E"                                <<< 'USER_UID=1000'
envs=(IMAGE_REGISTRY=evil.example GITHUB_PAT=dummy-not-a-secret) args=(-s -j4 --environment-overrides -n login) not='evil\.example'
case_ make-environment-overrides fail "$E"                              <<< 'USER_UID=1000'
envs=(MAKEFLAGS=e IMAGE_REGISTRY=evil.example GITHUB_PAT=dummy-not-a-secret) args=(-n login) not='evil\.example'
case_ makeflags-e              fail "$E"                                <<< 'USER_UID=1000'
envs=(GNUMAKEFLAGS=-e IMAGE_REGISTRY=evil.example GITHUB_PAT=dummy-not-a-secret) args=(-n login) not='evil\.example'
case_ gnumakeflags-e           fail "$E"                                <<< 'USER_UID=1000'
# `unexport` keeps the caller's BASH_ENV out of every RECIPE shell (help's first line).
envs=(BASH_ENV="$tmp/bash_env.sh") args=(help) not='BASH_ENV-SOURCED: echo "Usage'
case_ bash-env-not-in-recipes  pass 'check-env[^ ]* +[^ ]* - Check'     <<< 'USER_UID=1000'
# make >= 4.4 also applies it to $(shell). make 4.3 hands $(shell) its STARTUP env, so
# the caller's own BASH_ENV still runs at parse time there: a known limit, asserted so
# the case flips if it ever changes. (.env can no longer set BASH_ENV on any version.)
if [ "$(printf '%s\n' 4.4 "$mver" | sort -V | sed -n 1p)" = 4.4 ]; then
    envs=(BASH_ENV="$tmp/bash_env.sh") args=(help) not='BASH_ENV-SOURCED'
    case_ bash-env-not-in-shell-fn pass 'check-env[^ ]* +[^ ]* - Check'  <<< 'USER_UID=1000'
else
    envs=(BASH_ENV="$tmp/bash_env.sh") args=(help)
    case_ "bash-env-make-$mver-limit" pass 'BASH_ENV-SOURCED: '         <<< 'USER_UID=1000'
fi
args=(FOO=e --no-print-directory --trace help) not="$E"
case_ no-false-e               pass 'check-env[^ ]* +[^ ]* - Check'     <<< 'USER_UID=1000'
# MAKEFILES makes make read a makefile from the environment before this one.
envs=(MAKEFILES="$tmp/evil.mk" GITHUB_PAT=dummy-not-a-secret) args=(-n login) not='evil\.example'
case_ makefiles-env            fail 'MAKEFILES is set .*refusing to load make code from the environment' <<< 'USER_UID=1000'
envs=(MAKEFILES="$tmp/evil-hide.mk" GITHUB_PAT=dummy-not-a-secret) args=(-n login) not='evil\.example'
case_ makefiles-env-emptied    fail 'MAKEFILES is set .*refusing to load make code from the environment' <<< 'USER_UID=1000'

# --- keys refused in .env (secrets, shell-only switches, registry selectors) -------
args=(check-env)
case_ secret-plain             fail "^\.env:1: GITHUB_PAT $SEC"          <<< 'GITHUB_PAT=x'
args=(check-env)
case_ secret-export            fail "^\.env:1: 'export' prefix"          <<< 'export GITHUB_PAT=x'
args=(check-env)
case_ secret-override          fail "$L"                                <<< 'override USER_PWD := x'
args=(check-env)
case_ secret-private           fail "$L"                                <<< 'private ROOT_PWD = x'
args=(check-env)
case_ secret-define            fail "$L"                                < <(printf 'define GPG_PASSPHRASE\nx\nendef\n')
args=(check-env)
case_ secret-eval              fail "$L"                                <<< '$(eval GH_TOKEN=x)'
args=(check-env)
case_ secret-crlf              fail "^\.env:1: GITHUB_TOKEN $SEC"        < <(printf 'GITHUB_TOKEN=x\r\n')
args=(help)
case_ secret-help-too          fail "^\.env:1: GITHUB_PAT $SEC"          <<< 'GITHUB_PAT=x'
args=(check-local-push) not='published by CI'
case_ allow-local-push         fail "^\.env:1: ALLOW_LOCAL_PUSH $SHO"    <<< 'ALLOW_LOCAL_PUSH=1'
args=(check-local-push) not='published by CI'
case_ allow-local-push-export  fail "^\.env:1: 'export' prefix"          <<< 'export ALLOW_LOCAL_PUSH=1'
args=(check-go-push) not='local-only by project policy'
case_ allow-go-push            fail "^\.env:1: ALLOW_GO_PUSH $SHO"       <<< 'ALLOW_GO_PUSH=1'
args=(check-registry)
case_ registry-override        fail "$L"                                <<< 'override IMAGE_REGISTRY := evil.example'
args=(check-registry)
case_ registry-plain           fail "^\.env:1: IMAGE_REGISTRY $CMD"      <<< 'IMAGE_REGISTRY=evil.example'
args=(check-registry)
case_ owner-override           fail "$L"                                <<< 'override REGISTRY_OWNER := attacker'
args=(check-registry)
case_ owner-plain              fail "^\.env:1: REGISTRY_OWNER $CMD"      <<< 'REGISTRY_OWNER=attacker'
args=(help)
case_ trust-container          fail "^\.env:1: TRUST_CONTAINER $SHO"     <<< 'TRUST_CONTAINER=1'
args=(help)
case_ gpg-secret-key-file      fail "^\.env:2: GPG_SECRET_KEY_FILE $SHO" < <(printf '# key\nGPG_SECRET_KEY_FILE=/tmp/k.key\n')
args=(help)
case_ gpg-ownertrust-file      fail "^\.env:1: GPG_OWNERTRUST_FILE $SHO" <<< 'GPG_OWNERTRUST_FILE=/tmp/t.txt'
args=(help)
case_ unknown-key              fail '^\.env:1: IMG is not allowed in \.env \(unknown key; allowed: USER_UID ' <<< 'IMG=x'

# --- injection values for every key that reaches a command line --------------------
args=(help)
case_ inject-user-name         fail '^\.env:1: USER_NAME: must be a Linux user name'  <<< 'USER_NAME=x;id'
args=(help)
case_ inject-user-uid          fail '^\.env:1: USER_UID: must be a number'            <<< 'USER_UID=1000 -t evil'
args=(help)
case_ inject-user-gid          fail '^\.env:1: USER_GID: must be a number'            <<< "USER_GID='1000;id'"
args=(help)
case_ inject-registry-user     fail '^\.env:1: REGISTRY_USER: must be a GitHub login' <<< "REGISTRY_USER='a -p x'"
args=(help)
case_ inject-github-user       fail '^\.env:1: GITHUB_USER: must be a GitHub login'   <<< 'GITHUB_USER=a;id'
args=(help)
case_ inject-goprivate         fail '^\.env:1: GOPRIVATE: must be comma-separated'    <<< "GOPRIVATE='a b'"
args=(help)
case_ inject-sign-commits      fail '^\.env:1: SIGN_COMMITS: must be exactly 1'       <<< 'SIGN_COMMITS=yes'
args=(help)
case_ unquoted-dollar          fail '^\.env:1: GIT_USER_NAME: an unquoted value may not contain' <<< 'GIT_USER_NAME=$(shell id)'
args=(help)
case_ dquote-backtick          fail '^\.env:1: GIT_USER_NAME: a double-quoted value needs'       <<< 'GIT_USER_NAME="`id`"'
args=(help)
case_ unquoted-trailing-space  fail '^\.env:1: GIT_USER_NAME: an unquoted value may not start or end' <<< 'GIT_USER_NAME=x '

# --- grammar --------------------------------------------------------------------
args=(help)
case_ utf8-bom                 fail '^\.env:1: starts with a UTF-8 BOM'   < <(printf '\xef\xbb\xbfUSER_UID=1000\n')
args=(help)
case_ duplicate-key            fail '^\.env:3: USER_UID set twice \(first on line 1\)' < <(printf 'USER_UID=1000\n\nUSER_UID=1001\n')
args=(help)
case_ bundler-spacing          fail "^\.env:1: spaces around '='"         <<< "GITHUB_USER = 'me'"
args=(help)
case_ control-char             fail '^\.env:1: contains a control character' < <(printf 'GIT_USER_NAME=a\tb\n')
args=("${SHOW[@]}") not='^GUN=\[ok\]'
case_ bad-line-mid-file        fail '^\.env:3: not a KEY=VALUE line'      < <(printf 'GIT_USER_NAME=ok\nUSER_UID=1\nnot a line\n')
args=("${SHOW[@]}") not='^GUN=\[ok\]'
case_ nul-byte                 fail '^\.env: contains a NUL byte'         < <(printf 'GIT_USER_NAME=ok\n\000\n')

# --- precedence and decoding (must pass) -----------------------------------------
envs=('GIT_USER_NAME=a$b#c\#d') args=("${SHOW[@]}")
case_ env-byte-exact           pass '^GUN=\[a\$b#c\\#d\]$'               <<< 'GIT_USER_NAME=from-env-file'
envs=('GIT_USER_NAME=') args=("${SHOW[@]}")
case_ empty-export-wins        pass '^GUN=\[\]$'                          <<< 'GIT_USER_NAME=from-env-file'
args=("${SHOW[@]}")
case_ env-file-used            pass '^GUN=\[q\$b  #c\\#d \]$'             < <(printf "GIT_USER_NAME='q\$b  #c\\\\#d '\nUSER_UID=4242\n")
args=("${SHOW[@]}")
case_ env-file-uid             pass '^UID=\[4242\]$'                      <<< 'USER_UID=4242'
args=("${SHOW[@]}" GIT_USER_NAME=cl)
case_ command-line-wins        pass '^GUN=\[cl\]$'                        <<< 'GIT_USER_NAME=from-env-file'
args=("${SHOW[@]}" IMAGE_REGISTRY=reg.example)
case_ command-line-registry    pass '^IMG=\[reg\.example/example-owner/docker-ubuntu-base:' <<< 'USER_UID=1000'
envs=(IMAGE_REGISTRY=evil.example) args=("${SHOW[@]}") not='evil'
case_ env-registry-ignored     pass '^IMG=\[ghcr\.io/example-owner/'      <<< 'USER_UID=1000'
args=("${SHOW[@]}")
case_ crlf-stripped            pass '^GUN=\[crlf\]$'                      < <(printf 'GIT_USER_NAME=crlf\r\n')
args=("${SHOW[@]}")
case_ no-final-newline         pass '^GUN=\[nonl\]$'                      < <(printf 'GIT_USER_NAME=nonl')
args=(help)
case_ help-with-env            pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
args=(check-env)
case_ healthy                  pass 'docker'                              <<< 'USER_UID=1000'
# The contract is rc 0 and no ERROR line (other output may appear).
args=(check-registry) not='ERROR'
case_ registry-healthy         pass ''                                    <<< 'USER_UID=1000'

# --- run-* host paths (stub docker; real docker never runs) ----------------------
# _shq: the evil name reaches docker as ONE argument, byte-exact, and runs nothing.
qkey="$(printf '%s' "$evil_key" | sed 's/[][\.*^$()+?{}|]/\\&/g')"
envs=("${STUB[@]}" GPG_SECRET_KEY_FILE="$evil_key") args=(run-base) post='[ ! -e "$tmp/pwned" ]'
case_ run-key-path-quoted      pass "^ARG=$qkey:/run/host-gpg/secret\.key:ro\$"  <<< 'USER_UID=1000'
HP='may not contain whitespace or a glob character'
envs=("${STUB[@]}" GPG_SECRET_KEY_FILE="$tmp/keys/sp ace.key") args=(run-base) not='^ARG=run'
case_ run-key-path-space       fail "ERROR: GPG_SECRET_KEY_FILE: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=("${STUB[@]}" GPG_OWNERTRUST_FILE="$tmp/keys/*.key") args=(run-base) not='^ARG=run'
case_ run-trust-path-glob      fail "ERROR: GPG_OWNERTRUST_FILE: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=("${STUB[@]}" TRUST_CONTAINER=1 SSH_AUTH_SOCK="$tmp/keys/a?ent") args=(run-go) not='^ARG=run'
case_ run-ssh-sock-glob        fail "ERROR: SSH_AUTH_SOCK: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=(GPG_SECRET_KEY_FILE="$tmp/keys/a"$'\t'"b") args=(check-host-paths)
case_ host-path-tab            fail "ERROR: GPG_SECRET_KEY_FILE: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=(GPG_SECRET_KEY_FILE="$tmp/keys/a"$'\n'"b") args=(check-host-paths)
case_ host-path-newline        fail "ERROR: GPG_SECRET_KEY_FILE: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=(GPG_OWNERTRUST_FILE="$tmp/keys/[g]lob.key") args=(check-host-paths)
case_ host-path-bracket        fail "ERROR: GPG_OWNERTRUST_FILE: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=("${STUB[@]}" SSH_AUTH_SOCK="$tmp/keys/a?ent") args=(run-base)
case_ ssh-sock-unused-ok       pass '^ARG=run$'                           <<< 'USER_UID=1000'

# --- run-* resolves the image once and runs it by id; parse makes no docker call --
# docker run ends with the inspected id, then bash; the tag never reaches docker run.
envs=("${STUB[@]}") args=(run-base) not='^ARG=.*docker-ubuntu-base'
post='[ "$(tail -n 2 <<< "$out" | tr "\n" " ")" = "ARG=$GOOD_ID ARG=bash " ]'
case_ run-by-image-id          pass "^ARG=$GOOD_ID\$"                      <<< 'USER_UID=1000'
envs=("${STUB[@]}" STUB_ID=not-an-id) args=(run-base) not='^ARG=run$'
case_ run-refuses-non-id       fail 'ERROR: cannot resolve image .* to an image id' <<< 'USER_UID=1000'
# run-go mounts the launch dir under the DEV_USER of that same single inspect.
envs=("${STUB[@]}") args=(run-go) post='[ "$(grep -cx "A=inspect" "$DLOG")" = 1 ]'
case_ run-go-one-inspect       pass '^ARG=.*:/home/user/host_launchdir$'  <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(help) post='[ ! -e "$DLOG" ]'
case_ help-zero-docker-calls   pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
envs=("${STUB[@]}" STUB_REF="ghcr.io/example-owner/docker-ubuntu-base:$UBV" STUB_IMAGE_ID=feedface0001) args=(delete-base)
post='[ "$(grep -cx "A=rmi" "$DLOG")" = 1 ] && grep -qx "A=feedface0001" "$DLOG"'
case_ delete-base-present      pass '^docker rmi -f feedface0001$'        <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(delete-base)
post='[ "$(grep -cx "A=images" "$DLOG")" = 3 ] && ! grep -qx "A=rmi" "$DLOG"'
case_ delete-base-absent       pass ''                                    <<< 'USER_UID=1000'

# --- hostile registry/image values are data, never code (marker: $tmp/pwned) -----
RO='ERROR: REGISTRY_OWNER .* is not a valid lowercase GHCR namespace'
envs=("${STUB[@]}") args=(check-registry 'REGISTRY_OWNER=x$$(touch pwned)') post='[ ! -e "$tmp/pwned" ]'
case_ owner-dollar-paren       fail "$RO"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(check-registry 'REGISTRY_OWNER=x`touch pwned`') post='[ ! -e "$tmp/pwned" ]'
case_ owner-backtick           fail "$RO"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(check-registry "REGISTRY_OWNER=x'\$\$(touch pwned)'") post='[ ! -e "$tmp/pwned" ]'
case_ owner-squote-dollar      fail "$RO"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(help 'REGISTRY_OWNER=x;touch pwned;') post='[ ! -e "$tmp/pwned" ]'
case_ owner-help-parse         pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
# shellcheck disable=SC2034  # H_IMG and H_USER are read by the eval'd post check
H_IMG="a b'c\$(touch pwned)"
envs=("${STUB[@]}") args=(run-base "IMAGE_NAME=a b'c\$\$(touch pwned)")
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=$H_IMG" "$DLOG"'
case_ image-name-one-word      pass '^ARG=bash$'                          <<< 'USER_UID=1000'
H_USER='a$(touch pwned)`touch pwned`'
envs=("${STUB[@]}" GITHUB_PAT=fake "GITHUB_USER=$H_USER") args=(login)
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=$H_USER" "$DLOG"'
case_ login-user-one-word      pass '^ARG=--password-stdin$'              <<< 'USER_UID=1000'
# Every other recipe paste of an image name: one literal word, nothing run. `$b` must
# survive the sub-make that smoke-base calls (it expands a `$` again).
envs=("${STUB[@]}") args=(smoke-base 'IMAGE_NAME=a$$b')
post='grep -qxF "S=a\$b" "$DLOG"'
case_ smoke-base-dollar        pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(smoke-base 'IMAGE_NAME=x$$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "S=x\$(touch pwned)" "$DLOG"'
case_ smoke-base-cmdsubst      pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(smoke-image 'IMG=x$$(touch pwned)' MANIFESTS=base/.mise.toml)
post='[ ! -e "$tmp/pwned" ] && grep -qxF "S=x\$(touch pwned)" "$DLOG"'
case_ smoke-image-img          pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(build-base 'IMAGE_NAME=x$$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=x\$(touch pwned)" "$DLOG"'
case_ build-base-tag           pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(delete-base 'IMAGE_NAME=x$$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=--filter=reference=x\$(touch pwned)" "$DLOG"'
case_ delete-ref-literal       pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(delete-base 'IMAGE=x$$(touch pwned)' IMAGE_NAME=n IMAGE_INLINE_CACHE_NAME=c)
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=label=x\$(touch pwned)" "$DLOG"'
case_ delete-label-literal     pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(smoke-red 'IMAGE_NAME=x$$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "S=x\$(touch pwned)" "$DLOG"'
case_ smoke-red-args           pass ''                                    <<< 'USER_UID=1000'
# podman-docker answers .Id as bare hex: accepted, and that id is what runs.
envs=("${STUB[@]}" STUB_ID="${GOOD_ID#sha256:}") args=(run-base)
post='[ "$(tail -n 2 <<< "$out" | tr "\n" " ")" = "ARG=${GOOD_ID#sha256:} ARG=bash " ]'
case_ run-bare-hex-id          pass "^ARG=${GOOD_ID#sha256:}\$"            <<< 'USER_UID=1000'
# A newline in an image/registry selector is refused at parse time, by name only.
envs=("${STUB[@]}") args=(help "IMAGE_REGISTRY=a"$'\n'"touch pwned") not='touch pwned' post='[ ! -e "$tmp/pwned" ]'
case_ newline-selector         fail 'IMAGE_REGISTRY IMAGE_NAME .*: contains a newline' <<< 'USER_UID=1000'

# --- .env.example: check-env greps it for secrets and runs the loader over it -----
for line in 'GITHUB_PAT=x' 'run-go: GITHUB_PAT = x' 'define USER_PWD' '  export  ROOT_PWD ?= x'; do
    example="$line" args=(check-env)
    case_ "example:${line:0:20}" fail '\.env\.example sets a secret' < /dev/null
done
example='TRUST_CONTAINER=1' args=(check-env)
case_ example-shell-only       fail "^\.env\.example:1: TRUST_CONTAINER $SHO" < /dev/null
example='IMAGE_REGISTRY=x' args=(check-env)
case_ example-selector         fail "^\.env\.example:1: IMAGE_REGISTRY $CMD"  < /dev/null
# The grep is derived from SECRET_VARS: a name added there is refused too.
example='FAKE_SECRET_X=x' args=(-f Makefile.fake check-env)
case_ example-derived-secret   fail '\.env\.example sets a secret \(FAKE_SECRET_X, ' < /dev/null
# check-env reads ROOT's files, not the cwd's: run from sub/ (bad .env.example there).
dir=sub args=(-f ../Makefile check-env)
case_ check-env-root-anchored  pass 'docker'                              <<< 'USER_UID=1000'
dir=sub example='GITHUB_PAT=x' args=(-f ../Makefile check-env)
case_ check-env-root-example   fail '\.\./\.env\.example sets a secret'    < /dev/null

# --- the loader alone: a bad line anywhere prints NOTHING (no partial assignment) -
n=$((n + 1))
spec="$(cd "$tmp" && env -i PATH="$PATH" HOME="$HOME" make -s -f Makefile -f probe.mk __spec 2>/dev/null)"
printf 'GIT_USER_NAME=ok\nUSER_UID=1\nGITHUB_PAT=x\n' > "$tmp/.env"
# shellcheck disable=SC2086  # $spec is a word list by design
lout="$(env -i PATH="$PATH" bash "$tmp/scripts/env-load.sh" "$tmp/.env" $spec 2>"$tmp/lerr")"; lrc=$?
if [ "$lrc" -eq 1 ] && [ -z "$lout" ] && [ -n "$spec" ] && grep -E "^\.env:3: GITHUB_PAT $SEC" "$tmp/lerr" >/dev/null; then
    printf '  %-30s %s OK\n' loader-no-partial-output fail
else
    printf '  %-30s WRONG: rc=%s stdout=%s bytes spec=%s words: %s\n' loader-no-partial-output "$lrc" "${#lout}" "$(wc -w <<< "$spec")" "$(head -1 "$tmp/lerr")"
    fails=$((fails + 1))
fi

echo "CHECK-ENV-TEST: $((n - fails)) passed, $fails failed (of $n)"
[ "$fails" -eq 0 ]
