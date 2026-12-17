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
#     image selector is refused at parse time;
#   - the container opt-ins (DOCKER_SOCKET, PODMAN_SOCKET, DOCKER_NESTED,
#     PODMAN_NESTED), for EVERY run-*: none adds nothing (run-go: no docker.sock);
#     each adds exactly its flags, contiguous, and its one warning; 0/empty is off;
#     any other value, a .env value, DOCKER_SOCKET+DOCKER_NESTED, a missing or
#     non-socket path (a real AF_UNIX socket is the positive control), a relative
#     path or one with `:`/`,`, a non-unix docker context, a rootless/userns engine
#     and an empty XDG_RUNTIME_DIR (PODMAN_SOCKET) are refused before docker run;
#     so are PODMAN_SOCKET+PODMAN_NESTED, a failing `docker info` (daemon down:
#     `[]` + rc 1; podman-docker: rc 125), a nested opt-in on an image without the
#     DEV_NESTED_OPTINS=1 marker, and a bad DOCKERD_WAIT_SECONDS (a good one is
#     forwarded by value, only with DOCKER_NESTED); each warning ends in what it
#     grants (root on the host / your host account), and the "NOT forwarded" notice
#     names every active opt-in;
#     help/check-env with junk values exported still pass with zero docker calls;
#   - run-* pulls an ABSENT image (`image ls -q` rc 0, empty): `docker pull -- REF`
#     once, before the secret dir exists, progress off stdout; one inspect, run by
#     its id; a failed pull is refused with a cause-neutral message and no secret
#     dir left; a failed ls (daemon down) is refused without a pull; no case with a
#     present image pulls (global, with a denominator), a podman-docker present
#     image included; no refusal that needs nothing from the image inspects or pulls;
#   - WORKSPACE (command line only), for every run-*: the project is bind-mounted at
#     its resolved path (through a symlink) with -w there, as one literal argument;
#     each refusal (relative, literal ~, missing, a file, $HOME, a parent of it,
#     ~/.ssh/x, outside $HOME, the image user's home, `,`, whitespace, glob,
#     newline, .env) names the variable only and runs before docker run; an
#     environment value is ignored with a warning; the grant, uid-mismatch and
#     rootless-engine warnings; run-go mounts nothing else and sets no --name;
#   - REGISTRY_OWNER comes from the Makefile's own checkout under `make -f` from
#     another repo (another origin owner).
# The .env fixtures are literal make/shell text on purpose (single-quoted).
# shellcheck disable=SC2016
set -uo pipefail
# Fixture repos below are throwaway: a caller's repo-redirect variables (GIT_DIR=<a linked
# worktree's gitdir>, GIT_WORK_TREE=<a copy>) made `git init` rewrite core.worktree in the
# caller's SHARED .git/config (measured incident). Unset once here, not per call.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp" "${gx:-}"' EXIT
mkdir -p "$tmp/scripts"
cp "$here/Makefile" "$tmp/"
cp "$here/scripts/env-load.sh" "$tmp/scripts/"
git -C "$tmp" init -q && git -C "$tmp" remote add origin https://github.com/example-owner/docker-ubuntu.git
# --setup-only: stop once the fixture repo exists (the git-env-immune case at the end runs it).
[ "${1:-}" != --setup-only ] || { git -C "$tmp" config --get remote.origin.url; exit 0; }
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
__owner:
	@printf 'OWNER=[%s]\n' '$(REGISTRY_OWNER)'
EOF
printf 'echo "BASH_ENV-SOURCED: ${BASH_EXECUTION_STRING:0:40}" >&2\n' > "$tmp/bash_env.sh"
mver="$(cd "$tmp" && env -i PATH="$PATH" make -s -f probe.mk __ver 2>/dev/null || true)"
printf 'USER_PWD := x\n' > "$tmp/extra.mk"
printf 'override IMAGE_REGISTRY := evil.example\n' > "$tmp/evil.mk"
printf 'override IMAGE_REGISTRY := evil.example\noverride MAKEFILES :=\n' > "$tmp/evil-hide.mk"
# A stub docker (first on PATH only in the cases that set envs=(PATH=...)). Every
# call is logged to $DOCKER_LOG (a CALL line, then one A= line per argument). image
# context (inspect) prints $STUB_CTX; info prints $STUB_SECOPTS and exits
# $STUB_INFO_RC (default 0: real docker 29 with the daemon down prints `[]` and exits
# 1; podman-docker fails the template and exits 125). image
# inspect answers as `-f '{{println .ID}}{{range .Config.Env}}...'` would: the id
# ($STUB_ID, default a well-formed sha256 id), then DEV_UID/DEV_GID/DEV_USER
# (DEV_UID=$STUB_DEVUID, default 1000; DEV_USER=$STUB_DEVUSER, default user; none
# with STUB_NODEV: an image from an older base) and,
# when non-empty, $STUB_NESTED (the image's nested-opt-in marker; empty = an image
# built before the opt-ins), then `@digest $STUB_DIGEST` when set. With STUB_ABSENT
# the image is not local until a pull has created the $STUB_PULLED marker: inspect
# says "No such image" and exits 1; after the pull it answers with $STUB_PULLED_ID
# when set. pull prints progress on stdout, then fails with $STUB_PULL_RC (its error,
# $STUB_PULL_ERR, on stderr) or creates the marker (not with STUB_PULL_NOMARK: a
# pull that "succeeds" but leaves nothing to inspect). pull also prints
# SECDIR-AT-PULL on stderr when a run-* secret dir already exists under
# $XDG_RUNTIME_DIR (the pull must come before the secret mktemp). image ls -q answers
# like real docker and podman: a short id when the image is present (STUB_ABSENT
# unset, or the pull marker exists), nothing when absent, rc 0 either way; with
# STUB_LS_RC != 0 it prints $STUB_LS_ERR on stderr and exits STUB_LS_RC (daemon down).
# STUB_INSPECT_RC != 0 makes inspect fail on a present image. With STUB_PODMAN, inspect
# behaves as podman-docker 5.7 (measured): a format with `println .Id}}` exits 125
# ("can't evaluate field Id"; podman accepts `.ID`, and bare `{{.Id}}`); images
# prints $STUB_IMAGE_ID only for --filter=reference=$STUB_REF; run and login print
# their argv one ARG= line per argument.
mkdir -p "$tmp/bin" "$tmp/keys" "$tmp/sub" "$tmp/rt"
GOOD_ID="sha256:$(printf '0123456789abcdef%.0s' 1 2 3 4)"
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [ -n "${DOCKER_LOG:-}" ]; then { echo CALL; printf 'A=%s\n' "$@"; } >> "$DOCKER_LOG"; fi
case "${1:-}" in
    context) printf '%s\n' "$STUB_CTX" ;;
    info) printf '%s\n' "$STUB_SECOPTS"; exit "${STUB_INFO_RC:-0}" ;;
    image) if [ "${2:-}" = ls ]; then
               if [ "${STUB_LS_RC:-0}" != 0 ]; then echo "${STUB_LS_ERR:-stub: image ls failed}" >&2; exit "$STUB_LS_RC"; fi
               if [ -z "${STUB_ABSENT:-}" ] || [ -e "$STUB_PULLED" ]; then echo 0123456789ab; fi
               exit 0; fi
           if [ -n "${STUB_PODMAN:-}" ] && [[ "$*" == *'println .Id}}'* ]]; then
               echo "Error: template: inspect:1:21: executing \"inspect\" at <.Id>: can't evaluate field Id in type interface {}" >&2; exit 125; fi
           if [ "${STUB_INSPECT_RC:-0}" != 0 ]; then echo "stub: inspect failed" >&2; exit "$STUB_INSPECT_RC"; fi
           # STUB_SWAP_LINK: repoint that symlink at $STUB_SWAP_TO while run-* inspects (a race).
           if [ -n "${STUB_SWAP_LINK:-}" ]; then ln -sfn "$STUB_SWAP_TO" "$STUB_SWAP_LINK"; fi
           if [ -n "${STUB_ABSENT:-}" ] && [ ! -e "$STUB_PULLED" ]; then
               echo "Error response from daemon: No such image: ${*: -1}" >&2; exit 1; fi
           id="$STUB_ID"; if [ -e "${STUB_PULLED:-/nonexistent}" ] && [ -n "${STUB_PULLED_ID:-}" ]; then id="$STUB_PULLED_ID"; fi
           printf '%s\n' "$id"
           if [ -z "${STUB_NODEV:-}" ]; then printf 'DEV_UID=%s\nDEV_GID=1000\nDEV_USER=%s\n' "${STUB_DEVUID:-1000}" "${STUB_DEVUSER:-user}"; fi
           if [ -n "${STUB_NESTED:-}" ]; then printf '%s\n' "$STUB_NESTED"; fi
           if [ -n "${STUB_DIGEST:-}" ]; then printf '@digest %s\n' "$STUB_DIGEST"; fi ;;
    pull) echo "stub pull progress"
          if compgen -G "${XDG_RUNTIME_DIR:-/nonexistent}/docker-ubuntu.*" >/dev/null; then echo SECDIR-AT-PULL >&2; fi
          if [ "${STUB_PULL_RC:-0}" != 0 ]; then echo "${STUB_PULL_ERR:-Error response from daemon: stub pull refused}" >&2; exit "$STUB_PULL_RC"; fi
          if [ -z "${STUB_PULL_NOMARK:-}" ]; then : > "$STUB_PULLED"; fi ;;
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
# Real AF_UNIX sockets for the socket opt-ins (a bound socket inode outlives python),
# a regular file as the negative control, and a symlink to a socket.
mkdir -p "$tmp/s" "$tmp/rt/podman"
DSOCK="$tmp/s/docker.sock" PSOCK="$tmp/rt/podman/podman.sock"
for sp in "$DSOCK" "$PSOCK" "$tmp/s/a:b.sock" "$tmp/s/a,b.sock"; do
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$sp" \
        || { echo "harness: cannot create the socket fixture $sp" >&2; exit 2; }
done
: > "$tmp/s/regular"
ln -s "$DSOCK" "$tmp/s/link.sock"
for sp in "$DSOCK" "$PSOCK" "$tmp/s/link.sock"; do [ -S "$sp" ] || { echo "harness: $sp is not a socket" >&2; exit 2; }; done
[ ! -S "$tmp/s/regular" ] || { echo "harness: the regular-file control is a socket" >&2; exit 2; }
SGID="$(stat -Lc %g -- "$DSOCK")"
STUB=(PATH="$tmp/bin:$PATH" XDG_RUNTIME_DIR="$tmp/rt" DOCKER_LOG="$DLOG" STUB_ID="$GOOD_ID" STUB_PULLED="$tmp/pulled"
      STUB_CTX="unix://$DSOCK" STUB_SECOPTS='[name=apparmor name=seccomp,profile=builtin name=cgroupns]'
      STUB_NESTED=DEV_NESTED_OPTINS=1)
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
# ncalls VERB: how many logged docker calls had VERB as their first argument.
ncalls() { [ -e "$DLOG" ] || { echo 0; return; }; awk -v v="$1" 'f{c+=($0=="A=" v); f=0} /^CALL$/{f=1} END{print c+0}' "$DLOG"; }
# verbs: the first argument of every logged docker call (image calls as image:SUBCMD),
# in order, space-separated.
verbs() { [ -e "$DLOG" ] || return 0; awk '
    /^CALL$/ { if (c != "") printf "%s ", c; c = ""; k = 0; next }
    { k++; a = substr($0, 3); if (k == 1) c = a; else if (k == 2 && c == "image") c = c ":" a }
    END { if (c != "") printf "%s ", c }' "$DLOG"; }
# argv_of VERB: the argv of the first logged call whose first argument is VERB, \x1f-joined.
argv_of() { [ -e "$DLOG" ] || return 0; awk -v v="$1" '
    /^CALL$/ { if (done == 0 && f == v) { printf "%s", g; done = 1 } g = ""; f = ""; first = 1; next }
    { a = substr($0, 3); if (first) { f = a; first = 0 } g = g a "\037" }
    END { if (done == 0 && f == v) printf "%s", g }' "$DLOG"; }
# Global invariant, checked in every case: an image that is present (no STUB_ABSENT)
# is never pulled. present_runs counts the cases that inspected an image (denominator).
present_runs=0
case_() {
    local name="$1" want="$2" reason="$3" out rc got why=""
    n=$((n + 1))
    rm -f "$tmp/.env" "$tmp/.env.example" "$tmp/pwned" "$tmp/sub/pwned" "$DLOG" "$tmp/pulled"
    rm -rf "$tmp/rt"/docker-ubuntu.*
    cat > "$tmp/.env"
    if [ -n "$example" ]; then printf '%s\n' "$example" > "$tmp/.env.example"
    else cp "$here/.env.example" "$tmp/.env.example"; fi
    out="$(cd "$tmp/$dir" && env -i PATH="$PATH" HOME="$HOME" "${envs[@]}" make -s "${args[@]}" 2>&1)"; rc=$?
    got=pass; [ "$rc" -eq 0 ] || got=fail
    [ "$got" = "$want" ] || why="want=$want got=$got"
    grep -E "$reason" <<< "$out" >/dev/null || why="$why; reason /$reason/ not in output"
    if [ -n "$not" ] && grep -E "$not" <<< "$out" >/dev/null; then why="$why; /$not/ appeared"; fi
    if [ -n "$post" ] && ! eval "$post"; then why="$why; post-check failed: $post"; fi
    if [[ " ${envs[*]} " != *" STUB_ABSENT=1 "* ]] && [ "$(ncalls image)" -gt 0 ]; then
        present_runs=$((present_runs + 1))
        [ "$(ncalls pull)" = 0 ] || why="$why; the image was present, yet run-* pulled"
    fi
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
# ALLOW_GO_PUSH is gone (go publishes like base/java/dotnet): now an unknown key.
args=(help)
case_ allow-go-push-gone       fail '^\.env:1: ALLOW_GO_PUSH is not allowed in \.env \(unknown key' <<< 'ALLOW_GO_PUSH=1'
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
# run-go: one inspect, and no mount nor container name of its own (WORKSPACE is the
# only project mount; a fixed --name blocked two run-go at once).
# (Counts IMAGE inspects: `docker context inspect` is another inspect, `image ls` is not one.)
envs=("${STUB[@]}") args=(run-go) post='[ "$(verbs)" = "image:ls image:inspect run " ]'
not='docker\.sock|host_launchdir|^ARG=--name$|^ARG=(-v|--mount|-w)$'
case_ run-go-one-inspect       pass '^ARG=bash$'                          <<< 'USER_UID=1000'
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
envs=("${STUB[@]}") args=(check-registry 'REGISTRY_OWNER=x$(touch pwned)') post='[ ! -e "$tmp/pwned" ]'
case_ owner-dollar-paren       fail "$RO"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(check-registry 'REGISTRY_OWNER=x`touch pwned`') post='[ ! -e "$tmp/pwned" ]'
case_ owner-backtick           fail "$RO"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(check-registry "REGISTRY_OWNER=x'\$(touch pwned)'") post='[ ! -e "$tmp/pwned" ]'
case_ owner-squote-dollar      fail "$RO"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(help 'REGISTRY_OWNER=x;touch pwned;') post='[ ! -e "$tmp/pwned" ]'
case_ owner-help-parse         pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
# shellcheck disable=SC2034  # H_IMG and H_USER are read by the eval'd post check
H_IMG="a b'c\$(touch pwned)"
envs=("${STUB[@]}") args=(run-base "IMAGE_NAME=a b'c\$(touch pwned)")
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=$H_IMG" "$DLOG"'
case_ image-name-one-word      pass '^ARG=bash$'                          <<< 'USER_UID=1000'
H_USER='a$(touch pwned)`touch pwned`'
envs=("${STUB[@]}" GITHUB_PAT=fake "GITHUB_USER=$H_USER") args=(login)
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=$H_USER" "$DLOG"'
case_ login-user-one-word      pass '^ARG=--password-stdin$'              <<< 'USER_UID=1000'
# Every other recipe paste of an image name: one literal word, nothing run. A
# command-line value is raw text (the Makefile's _CMDLINE_VARS): `$b` stays `$b`,
# through the sub-make that smoke-base calls too.
envs=("${STUB[@]}") args=(smoke-base 'IMAGE_NAME=a$b')
post='grep -qxF "S=a\$b" "$DLOG"'
case_ smoke-base-dollar        pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(smoke-base 'IMAGE_NAME=x$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "S=x\$(touch pwned)" "$DLOG"'
case_ smoke-base-cmdsubst      pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(smoke-image 'IMG=x$(touch pwned)' MANIFESTS=base/.mise.toml)
post='[ ! -e "$tmp/pwned" ] && grep -qxF "S=x\$(touch pwned)" "$DLOG"'
case_ smoke-image-img          pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(build-base 'IMAGE_NAME=x$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=x\$(touch pwned)" "$DLOG"'
case_ build-base-tag           pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(delete-base 'IMAGE_NAME=x$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=--filter=reference=x\$(touch pwned)" "$DLOG"'
case_ delete-ref-literal       pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(delete-base 'IMAGE=x$(touch pwned)' IMAGE_NAME=n IMAGE_INLINE_CACHE_NAME=c)
post='[ ! -e "$tmp/pwned" ] && grep -qxF "A=label=x\$(touch pwned)" "$DLOG"'
case_ delete-label-literal     pass ''                                    <<< 'USER_UID=1000'
envs=("${STUB[@]}") args=(smoke-red 'IMAGE_NAME=x$(touch pwned)')
post='[ ! -e "$tmp/pwned" ] && grep -qxF "S=x\$(touch pwned)" "$DLOG"'
case_ smoke-red-args           pass ''                                    <<< 'USER_UID=1000'
# podman-docker answers .ID as bare hex: accepted, and that id is what runs.
envs=("${STUB[@]}" STUB_ID="${GOOD_ID#sha256:}") args=(run-base)
post='[ "$(tail -n 2 <<< "$out" | tr "\n" " ")" = "ARG=${GOOD_ID#sha256:} ARG=bash " ]'
case_ run-bare-hex-id          pass "^ARG=${GOOD_ID#sha256:}\$"            <<< 'USER_UID=1000'
# A newline in an image/registry selector is refused at parse time, by name only.
envs=("${STUB[@]}") args=(help "IMAGE_REGISTRY=a"$'\n'"touch pwned") not='touch pwned' post='[ ! -e "$tmp/pwned" ]'
case_ newline-selector         fail 'IMAGE_REGISTRY IMAGE_NAME .*: contains a newline' <<< 'USER_UID=1000'

# --- container opt-ins, for EVERY run-* (stub docker) ------------------------------
# runargs: the docker run argv as one \x1f-joined line; nargs: how many.
runargs() { sed -n 's/^ARG=//p' <<< "$out" | tr '\n' '\037'; }
nargs() { grep -c '^ARG=' <<< "$out" || true; }
# has_seq TARGET K TOKEN...: the run argv holds TOKEN... contiguously AND has exactly
# K more arguments than TARGET's default run (recorded by rec_base): its flags, no more.
declare -A BASE_N=()
rec_base() { BASE_N[$1]="$(nargs)"; [ "${BASE_N[$1]}" -gt 2 ]; }
has_seq() {
    local t="$1" k="$2" want; shift 2
    want="$(printf '%s\037' "$@")"
    [[ "$(runargs)" == *"$want"* ]] && [ "$(nargs)" -eq $(( ${BASE_N[$t]:-0} + k )) ]
}
OPT_WARN='run: (DOCKER|PODMAN)_(SOCKET|NESTED)=1'
# What each warning must say it grants (the whole line, to its end): DOCKER_SOCKET,
# DOCKER_NESTED and PODMAN_NESTED are root on the host (measured for PODMAN_NESTED:
# sudo can write the host-global /proc/sys/kernel/core_pattern); PODMAN_SOCKET is
# your host account (it can mount your home), and so root the next time you use sudo
# or docker (it can rewrite ~/.bashrc or ~/.ssh there).
ROOT_HOST='any process in this container is root on the host$'
HOST_ACCT='it acts as your host account \(it can mount your home\), and so as root on the host the next time you use sudo or docker$'
OPT_FLAGS='^ARG=(--privileged|--init|--cap-add|--device|--security-opt|--group-add|DOCKER_NESTED=1|CONTAINER_HOST=.*|.*:/var/run/docker\.sock|.*:/run/podman/podman\.sock|/var/lib/docker|.*/\.local/share/containers)$'
# shellcheck disable=SC2034  # the *_SEQ arrays are read by the eval'd post checks
DS_SEQ=(--group-add "$SGID" -v "$DSOCK:/var/run/docker.sock")
# shellcheck disable=SC2034
PS_SEQ=(--group-add "$(stat -Lc %g -- "$PSOCK")" -v "$PSOCK:/run/podman/podman.sock" -e CONTAINER_HOST=unix:///run/podman/podman.sock)
# shellcheck disable=SC2034
DN_SEQ=(--privileged --init -v /var/lib/docker -e DOCKER_NESTED=1)
# shellcheck disable=SC2034
PN_SEQ=(--cap-add SYS_ADMIN --security-opt apparmor=unconfined --security-opt seccomp=unconfined
        --security-opt systempaths=unconfined --device /dev/net/tun -v /home/user/.local/share/containers)
for t in run-base run-java run-go run-dotnet; do
    envs=("${STUB[@]}") args=("$t") not="$OPT_WARN|$OPT_FLAGS" post="rec_base $t"
    case_ "$t-no-optin"             pass '^ARG=bash$'                     <<< 'USER_UID=1000'
    envs=("${STUB[@]}" DOCKER_SOCKET=1) args=("$t") not='run: (PODMAN_|DOCKER_NESTED)'
    post="has_seq $t 4 \"\${DS_SEQ[@]}\""
    case_ "$t-docker-socket"        pass "^run: DOCKER_SOCKET=1: the host Docker socket is mounted: $ROOT_HOST" <<< 'USER_UID=1000'
    envs=("${STUB[@]}" PODMAN_SOCKET=1) args=("$t") not='run: (DOCKER_|PODMAN_NESTED)'
    post="has_seq $t 6 \"\${PS_SEQ[@]}\""
    case_ "$t-podman-socket"        pass "^run: PODMAN_SOCKET=1: the host podman socket is forwarded: $HOST_ACCT" <<< 'USER_UID=1000'
    envs=("${STUB[@]}" DOCKER_NESTED=1) args=("$t") not='run: (PODMAN_|DOCKER_SOCKET)'
    post="has_seq $t 6 \"\${DN_SEQ[@]}\" && ! grep -qx A=info \"\$DLOG\""
    case_ "$t-docker-nested"        pass "^run: DOCKER_NESTED=1: --privileged.*: $ROOT_HOST" <<< 'USER_UID=1000'
    envs=("${STUB[@]}" PODMAN_NESTED=1) args=("$t") not='run: (DOCKER_|PODMAN_SOCKET)'
    post="has_seq $t 12 \"\${PN_SEQ[@]}\""
    case_ "$t-podman-nested"        pass "^run: PODMAN_NESTED=1: .*CAP_SYS_ADMIN.*: $ROOT_HOST" <<< 'USER_UID=1000'
done
# Combinations: the two sockets; dockerd + podman nested (--privileged covers podman's
# relaxations, only its storage volume is added).
envs=("${STUB[@]}" DOCKER_SOCKET=1 PODMAN_SOCKET=1) args=(run-base)
post='has_seq run-base 10 "${DS_SEQ[@]}" "${PS_SEQ[@]}"'
case_ optin-both-sockets        pass '^run: PODMAN_SOCKET=1: '            <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_NESTED=1 PODMAN_NESTED=1) args=(run-base) not='^ARG=(--cap-add|--security-opt|--device)$'
post='has_seq run-base 8 "${DN_SEQ[@]}" -v /home/user/.local/share/containers && grep -q "^run: DOCKER_NESTED=1: " <<< "$out"'
case_ optin-both-nested         pass '^run: PODMAN_NESTED=1: '            <<< 'USER_UID=1000'
# Off: 0 and empty add nothing.
for v in 0 ''; do
    envs=("${STUB[@]}" DOCKER_SOCKET="$v" PODMAN_SOCKET="$v" DOCKER_NESTED="$v" PODMAN_NESTED="$v") args=(run-base)
    not="$OPT_WARN|$OPT_FLAGS" post='[ "$(nargs)" -eq "${BASE_N[run-base]}" ]'
    case_ "optin-off-[$v]"          pass '^ARG=bash$'                     <<< 'USER_UID=1000'
done
# Any other value is refused by the recipe, naming the variable, before any docker call.
# Every opt-in refusal of run-image ends with the docs pointer (the Makefile's
# OPTIN_SEE): each pattern below ends in $SEE.
SEE='; see docs/containers\.md: Troubleshooting$'
OB="must be exactly 1 \\(on\\) or empty/0 \\(off\\)$SEE"
for var in DOCKER_SOCKET PODMAN_SOCKET DOCKER_NESTED PODMAN_NESTED; do
    envs=("${STUB[@]}" "$var=yes") args=(run-base) not='^ARG=run$' post='[ ! -e "$DLOG" ]'
    case_ "optin-$var-yes"          fail "^ERROR: $var: $OB"              <<< 'USER_UID=1000'
done
args=(run-java 'DOCKER_SOCKET=1 1') envs=("${STUB[@]}") not='^ARG=run$'
case_ optin-two-words           fail "^ERROR: DOCKER_SOCKET: $OB"          <<< 'USER_UID=1000'
args=(run-go DOCKER_NESTED=true) envs=("${STUB[@]}") not='^ARG=run$'
case_ optin-command-line-junk   fail "^ERROR: DOCKER_NESTED: $OB"          <<< 'USER_UID=1000'
# .env cannot set any of them (shell/command line only).
for var in DOCKER_SOCKET DOCKER_SOCKET_PATH DOCKER_NESTED PODMAN_SOCKET PODMAN_SOCKET_PATH PODMAN_NESTED DOCKERD_WAIT_SECONDS WORKSPACE; do
    args=(help)
    case_ "env-file-$var"           fail "^\.env:1: $var $SHO"           <<< "$var=1"
done
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_NESTED=1) args=(run-base) not='^ARG=run$' post='[ ! -e "$DLOG" ]'
case_ optin-socket-and-dockerd  fail "^ERROR: DOCKER_SOCKET=1 and DOCKER_NESTED=1 both own /var/run/docker\\.sock.*$SEE" <<< 'USER_UID=1000'
# PODMAN_SOCKET sets CONTAINER_HOST, which makes every podman call --remote: the
# "nested" podman would silently run on the host. Refused like the Docker pair.
envs=("${STUB[@]}" PODMAN_SOCKET=1 PODMAN_NESTED=1) args=(run-base) not='^ARG=run$' post='[ ! -e "$DLOG" ]'
case_ optin-psock-and-pnested   fail "^ERROR: PODMAN_SOCKET=1 and PODMAN_NESTED=1: CONTAINER_HOST would send every podman call to the host.*$SEE" <<< 'USER_UID=1000'
# The "NOT forwarded" notice must not reassure while an opt-in can reach the host's
# agents, keys and token anyway: it names the active opt-ins.
NF='^run: host ssh/gpg agents, ~/\.ssh keys and the gh token are NOT forwarded \(TRUST_CONTAINER=1 forwards them; see README\)'
envs=("${STUB[@]}") args=(run-base) not='can read them from the host'
case_ notfwd-no-optin           pass "$NF\$"                               <<< 'USER_UID=1000'
for var in DOCKER_SOCKET PODMAN_SOCKET DOCKER_NESTED PODMAN_NESTED; do
    envs=("${STUB[@]}" "$var=1") args=(run-java)
    case_ "notfwd-$var"             pass "$NF, but $var=1 can read them from the host\$" <<< 'USER_UID=1000'
done
envs=("${STUB[@]}" DOCKER_NESTED=1 PODMAN_SOCKET=1) args=(run-go)
case_ notfwd-two-optins         pass "$NF, but DOCKER_NESTED=1, PODMAN_SOCKET=1 can read them from the host\$" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 TRUST_CONTAINER=1) args=(run-base) not='NOT forwarded'
case_ notfwd-trusted-silent     pass '^ARG=bash$'                          <<< 'USER_UID=1000'
# The nested opt-ins need this image's entry.sh/containers.conf/storage dir: an image
# without the DEV_NESTED_OPTINS=1 marker (built before them) is refused, not silently
# half-working. The socket opt-ins need nothing from the image.
OLD='image .* has no DEV_NESTED_OPTINS=1 \(built before the nested opt-ins\); rebuild it \(make build-[a-z]+\) or update it: docker pull -- [^ ]+'"$SEE"
for var in DOCKER_NESTED PODMAN_NESTED; do
    envs=("${STUB[@]}" STUB_NESTED= "$var=1") args=(run-dotnet) not='^ARG=run$'
    case_ "old-image-$var"          fail "^ERROR: $var=1: $OLD"           <<< 'USER_UID=1000'
done
envs=("${STUB[@]}" STUB_NESTED=DEV_NESTED_OPTINS=2 DOCKER_NESTED=1) args=(run-base) not='^ARG=run$'
case_ old-image-wrong-marker    fail "^ERROR: DOCKER_NESTED=1: $OLD"      <<< 'USER_UID=1000'
envs=("${STUB[@]}" STUB_NESTED= DOCKER_SOCKET=1 PODMAN_SOCKET=1) args=(run-base)
post='has_seq run-base 10 "${DS_SEQ[@]}" "${PS_SEQ[@]}"'
case_ old-image-sockets-ok      pass '^ARG=bash$'                          <<< 'USER_UID=1000'
envs=("${STUB[@]}" STUB_NESTED=) args=(run-base) not='DEV_NESTED_OPTINS'
case_ old-image-no-optin-ok     pass '^ARG=bash$'                          <<< 'USER_UID=1000'
# DOCKERD_WAIT_SECONDS (shell/command line only) reaches the container only with
# DOCKER_NESTED=1, as a validated decimal (start-dockerd.sh validates it again).
envs=("${STUB[@]}" DOCKER_NESTED=1 DOCKERD_WAIT_SECONDS=45) args=(run-base)
post='has_seq run-base 8 "${DN_SEQ[@]}" -e DOCKERD_WAIT_SECONDS=45' not='DOCKERD_WAIT_SECONDS ignored'
case_ dws-forwarded             pass '^ARG=bash$'                          <<< 'USER_UID=1000'
args=(run-base DOCKER_NESTED=1 DOCKERD_WAIT_SECONDS=0) envs=("${STUB[@]}")
post='has_seq run-base 8 "${DN_SEQ[@]}" -e DOCKERD_WAIT_SECONDS=0'
case_ dws-zero-command-line     pass '^ARG=bash$'                          <<< 'USER_UID=1000'
DW="^ERROR: DOCKERD_WAIT_SECONDS .*: must be a whole number of seconds, 0-9999, without a leading zero$SEE"
for v in 08 abc -1 10000 '1 2' '$(touch pwned)'; do
    envs=("${STUB[@]}" DOCKER_NESTED=1 "DOCKERD_WAIT_SECONDS=$v") args=(run-base) not='^ARG=run$' post='[ ! -e "$tmp/pwned" ]'
    case_ "dws-refused-[$v]"        fail "$DW"                            <<< 'USER_UID=1000'
done
envs=("${STUB[@]}" DOCKER_NESTED=1 DOCKERD_WAIT_SECONDS=$'1\n2') args=(run-base) not='^ARG=run$'
case_ dws-refused-newline       fail "^ERROR: DOCKERD_WAIT_SECONDS: contains a newline.*$SEE" <<< 'USER_UID=1000'
# Set without DOCKER_NESTED=1: not passed, one warning naming it (by name only, like
# SIGN_COMMITS), and the run goes on.
DWI='^run: DOCKERD_WAIT_SECONDS ignored \(DOCKER_NESTED is not 1\)$'
envs=("${STUB[@]}" DOCKERD_WAIT_SECONDS=abc) args=(run-base) not='DOCKERD_WAIT_SECONDS='
post='[ "$(nargs)" -eq "${BASE_N[run-base]}" ] && grep -x "ARG=bash" <<< "$out" >/dev/null'
case_ dws-unused-ignored        pass "$DWI"                                <<< 'USER_UID=1000'
args=(run-base DOCKER_NESTED=0 DOCKERD_WAIT_SECONDS=30) envs=("${STUB[@]}") not='DOCKERD_WAIT_SECONDS='
post='[ "$(nargs)" -eq "${BASE_N[run-base]}" ] && grep -x "ARG=bash" <<< "$out" >/dev/null'
case_ dws-nested-off-ignored    pass "$DWI"                                <<< 'USER_UID=1000'
# Socket path checks (all before docker run).
NS='no socket there'
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$tmp/s/missing.sock") args=(run-base) not='^ARG=run$'
case_ dsock-missing             fail "^ERROR: DOCKER_SOCKET_PATH .*missing\.sock: $NS \(check DOCKER_SOCKET_PATH, or the current context: docker context ls\)$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$tmp/s/regular") args=(run-base) not='^ARG=run$'
case_ dsock-regular-file        fail "^ERROR: DOCKER_SOCKET_PATH .*regular: $NS.*$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$DSOCK" STUB_CTX=tcp://192.0.2.1:2376) args=(run-base)
post='has_seq run-base 4 "${DS_SEQ[@]}" && ! grep -qx A=context "$DLOG"'
case_ dsock-path-override       pass '^ARG=bash$'                          <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$tmp/s/link.sock") args=(run-base)
post='has_seq run-base 4 --group-add "$SGID" -v "$tmp/s/link.sock:/var/run/docker.sock"'
case_ dsock-symlink-followed    pass '^ARG=bash$'                          <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$tmp/s/a:b.sock") args=(run-base) not='^ARG=run$'
case_ dsock-colon               fail "^ERROR: DOCKER_SOCKET_PATH .*: must be an absolute path without : or ,$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" PODMAN_SOCKET=1 PODMAN_SOCKET_PATH="$tmp/s/a,b.sock") args=(run-base) not='^ARG=run$'
case_ psock-comma               fail "^ERROR: PODMAN_SOCKET_PATH .*: must be an absolute path without : or ,$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH=s/docker.sock) dir=. args=(run-base) not='^ARG=run$'
case_ dsock-relative            fail "^ERROR: DOCKER_SOCKET_PATH .*: must be an absolute path.*$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 STUB_CTX=tcp://192.0.2.1:2376) args=(run-base) not='^ARG=run$'
case_ dsock-tcp-context         fail "^ERROR: DOCKER_SOCKET=1: docker context endpoint .* is not a local unix socket; only a local socket can be mounted \(run-\* needs a local daemon: docker context use default\)$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 STUB_CTX=) args=(run-base) not='^ARG=run$'
case_ dsock-no-context          fail "^ERROR: DOCKER_SOCKET=1: cannot read the current docker context endpoint \(run-\* needs a local daemon: docker context use default\)$SEE" <<< 'USER_UID=1000'
RL="with a rootless or userns-remapped Docker engine is not supported yet.*$SEE"
envs=("${STUB[@]}" DOCKER_SOCKET=1 STUB_SECOPTS='[name=seccomp,profile=builtin name=rootless name=cgroupns]') args=(run-base) not='^ARG=run$'
case_ dsock-rootless-engine     fail "$RL"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}" PODMAN_SOCKET=1 STUB_SECOPTS='[name=seccomp,profile=builtin name=userns]') args=(run-base) not='^ARG=run$'
case_ psock-userns-engine       fail "$RL"                                 <<< 'USER_UID=1000'
# `docker info` failing must refuse (fail closed), whatever it printed: real docker 29
# with the daemon down prints `[]` and exits 1 (measured); podman-docker cannot
# evaluate the template and exits 125 with nothing on stdout.
DI="docker info failed: the Docker daemon is not running, or docker is podman-docker.*$SEE"
envs=("${STUB[@]}" DOCKER_SOCKET=1 STUB_SECOPTS='[]' STUB_INFO_RC=1) args=(run-base) not='^ARG=run$'
case_ dsock-daemon-down         fail "$DI"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}" PODMAN_SOCKET=1 STUB_SECOPTS= STUB_INFO_RC=125) args=(run-base) not='^ARG=run$'
case_ psock-podman-docker       fail "podman-docker; these opt-ins support a Docker engine only$SEE"             <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET=1 STUB_SECOPTS=) args=(run-base) not='^ARG=run$'
case_ dsock-empty-docker-info   fail "$DI"                                 <<< 'USER_UID=1000'
envs=("${STUB[@]}" PODMAN_SOCKET=1 XDG_RUNTIME_DIR=) args=(run-base) not='^ARG=run$'
case_ psock-no-xdg-runtime-dir  fail "XDG_RUNTIME_DIR is empty.*systemctl --user enable --now podman\\.socket.*$SEE" <<< 'USER_UID=1000'
envs=("${STUB[@]}" PODMAN_SOCKET=1 XDG_RUNTIME_DIR= PODMAN_SOCKET_PATH="$PSOCK") args=(run-base)
post='has_seq run-base 6 "${PS_SEQ[@]}"'
case_ psock-path-no-xdg         pass '^ARG=bash$'                          <<< 'USER_UID=1000'
envs=("${STUB[@]}" PODMAN_SOCKET=1 PODMAN_SOCKET_PATH="$tmp/s/missing.sock") args=(run-base) not='^ARG=run$'
case_ psock-missing             fail "^ERROR: PODMAN_SOCKET_PATH .*: $NS \(start it: systemctl --user enable --now podman\.socket\)$SEE" <<< 'USER_UID=1000'
# A path with whitespace is refused (check-host-paths) only while its opt-in is on.
envs=("${STUB[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$tmp/s/sp ace.sock") args=(run-base) not='^ARG=run$'
case_ dsock-path-space          fail "ERROR: DOCKER_SOCKET_PATH: a host path for run-\* $HP" <<< 'USER_UID=1000'
envs=("${STUB[@]}" DOCKER_SOCKET_PATH="$tmp/s/sp ace.sock") args=(run-base) not="$OPT_FLAGS"
case_ dsock-path-unused-ok      pass '^ARG=bash$'                          <<< 'USER_UID=1000'
# help and check-env stay usable with every one exported, junk included, and ask
# docker nothing (a $(...) in a value stays data).
JUNK=(DOCKER_SOCKET=junk DOCKER_NESTED='1 1' PODMAN_SOCKET=yes PODMAN_NESTED=2
      DOCKER_SOCKET_PATH='a b*' 'PODMAN_SOCKET_PATH=$(shell touch pwned)' 'DOCKERD_WAIT_SECONDS=$(shell touch pwned)'
      'WORKSPACE=$(shell touch pwned) *')
envs=("${STUB[@]}" "${JUNK[@]}") args=(help) post='[ ! -e "$DLOG" ] && [ ! -e "$tmp/pwned" ]'
case_ help-optin-junk           pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${JUNK[@]}") args=(check-env) post='[ ! -e "$tmp/pwned" ]'
case_ check-env-optin-junk      pass 'docker'                              <<< 'USER_UID=1000'

# --- WORKSPACE: the project mount (stub docker; fixture HOME inside $tmp) ----------
# HOME is a fixture dir, never the caller's: run-* compares WORKSPACE with the
# resolved $HOME. STUB_DEVUID = this uid, so only the uid case warns about it.
WH="$tmp/home"
mkdir -p "$WH/proj" "$WH/.ssh/x" "$WH/a,b" "$WH/sp ace" "$tmp/outside" "$WH/q'\$(touch\${IFS}pwned)\`touch\${IFS}pwned\`" \
    "$WH/pro\$x" "$WH/\$(shell touch pwned)" "$WH/d\"q"
ln -s "$WH/sp ace" "$WH/lsp"
mkdir -p "$WH/proj2"
ln -s "$WH/proj" "$WH/link"
: > "$WH/file"
WHR="$(realpath -e "$WH")" || { echo "harness: cannot resolve $WH" >&2; exit 2; }
[ -d "$WHR/proj" ] && [ -L "$WH/link" ] && [ -f "$WH/file" ] || { echo "harness: WORKSPACE fixtures missing" >&2; exit 2; }
WS=("${STUB[@]}" HOME="$WH" STUB_DEVUID="$(id -u)")
# shellcheck disable=SC2034  # WS_SEQ is read by the eval'd post checks
WS_SEQ=(--mount "type=bind,src=$WHR/proj,dst=$WHR/proj" -w "$WHR/proj")
qwh="$(printf '%s' "$WHR" | sed 's/[][\.*^$()+?{}|]/\\&/g')"
WSG="^run: WORKSPACE: the container can write $qwh/proj, including \\.git/hooks and \\.git/config: code put there runs as you on the host the next time you use git or make in it\$"
WSUID='^run: WORKSPACE: owned by uid'
# Positive: through the symlink, the RESOLVED path, same path inside, -w there; on
# every run-*, contiguous and exactly 4 more arguments than that target's run with
# no WORKSPACE under the same fixture HOME (recorded first: no host identity there).
for t in run-base run-java run-go run-dotnet; do
    envs=("${WS[@]}") args=("$t") not='^ARG=(--mount|-w)$|WORKSPACE' post="rec_base ws-$t"
    case_ "$t-ws-none"             pass '^ARG=bash$'                     <<< 'USER_UID=1000'
    envs=("${WS[@]}") args=("$t" "WORKSPACE=$WH/link") not="$WSUID|ignored"
    post="has_seq ws-$t 4 \"\${WS_SEQ[@]}\" && [ \"\$(tail -n 2 <<< \"\$out\" | tr '\\n' ' ')\" = \"ARG=$GOOD_ID ARG=bash \" ]"
    case_ "$t-workspace"           pass "$WSG"                           <<< 'USER_UID=1000'
done
# An environment value (Jenkins exports WORKSPACE) is ignored, with one warning, by name only.
envs=("${WS[@]}" WORKSPACE="$WH/proj") args=(run-java) not='^ARG=(--mount|-w)$|/proj'
post='[ "$(nargs)" -eq "${BASE_N[ws-run-java]}" ]'
case_ ws-env-ignored            pass '^run: WORKSPACE from the environment or a makefile is ignored \(CI tools export one\); pass it on the make command line$' <<< 'USER_UID=1000'
# Warnings (never refusals): the directory's owner is not the image uid; a rootless engine.
envs=("${WS[@]}" STUB_DEVUID=4242) args=(run-java "WORKSPACE=$WH/proj") post='has_seq ws-run-java 4 "${WS_SEQ[@]}"'
case_ ws-uid-mismatch           pass "${WSUID} $(id -u) but the image user is uid 4242: .*; build a matching image: make build-java USER_UID=\\\$\\(id -u\\) USER_GID=\\\$\\(id -g\\)\$" <<< 'USER_UID=1000'
envs=("${WS[@]}" STUB_SECOPTS='[name=seccomp,profile=builtin name=rootless]') args=(run-java "WORKSPACE=$WH/proj")
post='has_seq ws-run-java 4 "${WS_SEQ[@]}"'
case_ ws-rootless-warns         pass '^run: WORKSPACE: the Docker engine is rootless or userns-remapped: the project looks root-owned inside' <<< 'USER_UID=1000'
# A hostile directory name is one literal argument and runs nothing.
# shellcheck disable=SC2034  # WSQ is read by the eval'd post check
WSQ="$WHR/q'\$(touch\${IFS}pwned)\`touch\${IFS}pwned\`"
envs=("${WS[@]}") args=(run-java "WORKSPACE=$WH/q'\$(touch\${IFS}pwned)\`touch\${IFS}pwned\`")
post='[ ! -e "$tmp/pwned" ] && [ ! -e "$WH/pwned" ] && [ ! -e "$WH/proj/pwned" ] && grep -qxF "ARG=type=bind,src=$WSQ,dst=$WSQ" <<< "$out"'
case_ ws-hostile-name           pass '^ARG=bash$'                          <<< 'USER_UID=1000'
# "$PWD" in a directory whose name holds a `$`: the literal name is mounted (make no
# longer expands a command-line value: `pro$x` used to mount `pro`).
envs=("${WS[@]}") args=(run-java "WORKSPACE=$WH/pro\$x")
post='grep -qxF "ARG=type=bind,src=$WHR/pro\$x,dst=$WHR/pro\$x" <<< "$out"'
case_ ws-dollar-literal         pass '^ARG=bash$'                          <<< 'USER_UID=1000'
# A directory named `$(shell touch pwned)`: nothing runs at parse time (make's cwd and
# the fixture home stay clean), on help and on run-java (refused: it has a space).
for t in help run-java; do
    envs=("${WS[@]}") args=("$t" "WORKSPACE=$WH/\$(shell touch pwned)")
    post='[ ! -e "$tmp/pwned" ] && [ ! -e "$WH/pwned" ]'
    if [ "$t" = help ]; then case_ "ws-shell-dir-$t" pass 'check-env[^ ]* +[^ ]* - Check' <<< 'USER_UID=1000'
    else case_ "ws-shell-dir-$t" fail "^ERROR: WORKSPACE: a host path for run-\\* $HP" <<< 'USER_UID=1000'; fi
done
# The same for any other command-line variable, known or made up: raw text, never run.
CLX=('IMG=x$(shell touch pwned)' 'MADEUP=$(shell touch pwned)' 'GITHUB_USER=$(shell touch pwned)')
for t in help run-java; do
    envs=("${WS[@]}") args=("$t" "${CLX[@]}") post='[ ! -e "$tmp/pwned" ] && [ ! -e "$WH/pwned" ]'
    case_ "cmdline-raw-$t" pass '' <<< 'USER_UID=1000'
done
envs=("${WS[@]}") args=(help 'GPG_SECRET_KEY_FILE=/x$(shell touch pwned)') post='[ ! -e "$tmp/pwned" ]'
case_ cmdline-raw-key-file      pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
# Made raw, a command-line variable must still be EXPORTED to recipes, as make does:
# the push guard reads ALLOW_LOCAL_PUSH from its environment.
args=(check-local-push ALLOW_LOCAL_PUSH=1) not='ERROR'
case_ cmdline-exported-local-push pass ''                                 <<< 'USER_UID=1000'
# push-go is guarded like push-base/java/dotnet: without ALLOW_LOCAL_PUSH it stops at
# check-local-push, before login or any build (no docker call, no GITHUB_PAT read).
envs=("${STUB[@]}") args=(push-go) not='GITHUB_PAT|docker build|Login'
post='[ -z "$(verbs)" ]'
case_ push-go-needs-allow-local fail '^ERROR: base/java/dotnet/go are published by CI' <<< 'USER_UID=1000'
# ENVIRONMENT values of variables outside RUNTIME_VARS are raw too (IMG is expanded at
# parse time by the newline guard; MANIFESTS/MODE/ALLOW_* by recipes).
envs=("${WS[@]}" 'IMG=$(shell touch pwned)' 'MANIFESTS=$(shell touch pwned)' 'MODE=$(shell touch pwned)'
      'ALLOW_LOCAL_PUSH=$(shell touch pwned)') args=(help)
post='[ ! -e "$tmp/pwned" ]'
case_ env-raw-img-manifests     pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
# The same for the variables expanded only inside a recipe line make -n prints
# (MANIFESTS in smoke-image, MODE in check-dotnet-support), and for SSH_AUTH_SOCK and
# HOME, which RUN_CREDS' $(wildcard) expands at parse time under TRUST_CONTAINER=1.
# Each sets only its own hostile variable (HOME too: it overrides the fixture HOME for
# this case only).
envs=("${WS[@]}" 'MANIFESTS=$(shell touch pwned)') args=(-n smoke-image IMG=x)
post='[ ! -e "$tmp/pwned" ]'
case_ env-raw-manifests-n       pass 'smoke-image\.sh'                     <<< 'USER_UID=1000'
envs=("${WS[@]}" 'MODE=$(shell touch pwned)') args=(-n check-dotnet-support)
post='[ ! -e "$tmp/pwned" ]'
case_ env-raw-mode-n            pass 'check-dotnet-support\.sh'            <<< 'USER_UID=1000'
envs=("${WS[@]}" TRUST_CONTAINER=1 'SSH_AUTH_SOCK=$(shell touch pwned)') args=(help)
post='[ ! -e "$tmp/pwned" ]'
case_ env-raw-ssh-auth-sock     pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
envs=("${WS[@]}" TRUST_CONTAINER=1 'HOME=$(shell touch pwned)') args=(help)
post='[ ! -e "$tmp/pwned" ]'
case_ env-raw-home              pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
# MAKEFILES on the command line, even empty, is refused (it becomes an override).
args=(help MAKEFILES=)
case_ makefiles-cmdline-empty   fail 'MAKEFILES is set .*refusing to load make code' <<< 'USER_UID=1000'
# make gives a WORKSPACE inside the ENVIRONMENT's MAKEFLAGS `command line` origin, in
# every assignment form: ignored, with its own warning (only make's own argv, read
# from /proc, counts).
WSMF="^run: WORKSPACE is ignored: its value is not an assignment on this make's command line \\(MAKEFLAGS in the environment, a parent make, or an option argument set it, or it is a := value make expanded\\); pass it as WORKSPACE=<dir> on the command line\$"
for mf in "WORKSPACE=$WH/proj" "WORKSPACE:=$WH/proj" "WORKSPACE::=$WH/proj" "WORKSPACE+=$WH/proj" "WORKSPACE?=$WH/proj" \
          "-s WORKSPACE:=$WH/proj" "-- WORKSPACE:=$WH/proj" "WORKSPACE\\ =$WH/proj"; do
    envs=("${WS[@]}" MAKEFLAGS="$mf") args=(run-java) not='^ARG=(--mount|-w)$|/proj'
    post='[ "$(nargs)" -eq "${BASE_N[ws-run-java]}" ]'
    case_ "ws-makeflags-[${mf%%"$WH"*}]" pass "$WSMF" <<< 'USER_UID=1000'
done
# A WORKSPACE word on argv that is NOT the effective assignment: an option argument
# (-I, -sI cluster, --include-dir prefix, -o, -W) or `?=` (whose effective value is
# not the word's), with a hostile MAKEFLAGS in the environment supplying the value
# make actually uses: ignored (only the LAST `=`/`:=`/`::=`/`:::=` word whose value
# equals make's effective value counts).
mkdir -p "$WH/evil"
for av in "-I|WORKSPACE=$WH/proj" "-sI|WORKSPACE=$WH/proj" "--include|WORKSPACE=$WH/proj" \
          "-o|WORKSPACE=$WH/proj" "-W|WORKSPACE=$WH/proj" "WORKSPACE?=$WH/proj"; do
    IFS='|' read -r -a avw <<< "$av"
    envs=("${WS[@]}" MAKEFLAGS="WORKSPACE=$WH/evil") args=("${avw[@]}" run-java) not='^ARG=(--mount|-w)$|/evil|/proj'
    post='[ "$(nargs)" -eq "${BASE_N[ws-run-java]}" ]'
    case_ "ws-argv-not-effective-[${av%%"$WH"*}]" pass "$WSMF" <<< 'USER_UID=1000'
done
# A WORKSPACE= line inside another argument (after a newline) is not an argv word.
envs=("${WS[@]}" MAKEFLAGS="WORKSPACE=$WH/evil") args=(run-java "FOO=x"$'\n'"WORKSPACE=$WH/evil") not='^ARG=(--mount|-w)$|/evil'
post='[ "$(nargs)" -eq "${BASE_N[ws-run-java]}" ]'
case_ ws-argv-newline-word      pass "$WSMF"                               <<< 'USER_UID=1000'
# An honoured value holding a newline, a backslash and `\n` text compares equal
# (both sides encoded): it reaches the path checks, which refuse the newline.
envs=("${WS[@]}") args=(run-java "WORKSPACE=$WH/a\\n"$'\n'"b") not='^ARG=run$|ignored'
post='[ ! -e "$DLOG" ]'
case_ ws-argv-encoded-honoured  fail "^ERROR: WORKSPACE: a host path for run-\\* $HP" <<< 'USER_UID=1000'
# Option-argument skipping, alone: MAKEFLAGS supplies the SAME value as the `-I`
# argument word, so only the skip (not the equality) can ignore it.
envs=("${WS[@]}" MAKEFLAGS="WORKSPACE=$WH/proj") args=(-I "WORKSPACE=$WH/proj" run-java) not='^ARG=(--mount|-w)$|/proj'
post='[ "$(nargs)" -eq "${BASE_N[ws-run-java]}" ]'
case_ ws-argv-skip-same-value   pass "$WSMF"                               <<< 'USER_UID=1000'
# Equality, alone: the last accepted word is `=` but a later `+=` changed the
# effective value; with no MAKEFLAGS only the equality check can ignore it.
envs=("${WS[@]}") args=("WORKSPACE=$WH/proj" 'WORKSPACE+=x' run-java) not='^ARG=(--mount|-w)$|/proj|ERROR'
post='[ "$(nargs)" -eq "${BASE_N[ws-run-java]}" ]'
case_ ws-argv-append-not-equal  pass "$WSMF"                               <<< 'USER_UID=1000'
# The LAST word is the one make uses: evil then proj mounts proj.
envs=("${WS[@]}") args=(run-java "WORKSPACE=$WH/evil" "WORKSPACE=$WH/proj") not='/evil|ignored'
post='grep -qxF "ARG=type=bind,src=$WHR/proj,dst=$WHR/proj" <<< "$out"'
case_ ws-argv-last-word-wins    pass "$WSG"                                <<< 'USER_UID=1000'
# make strips leading blanks from the value; so does the comparison.
envs=("${WS[@]}") args=(run-java "WORKSPACE= $WH/proj") not='ignored'
post='grep -qxF "ARG=type=bind,src=$WHR/proj,dst=$WHR/proj" <<< "$out"'
case_ ws-argv-leading-blank     pass "$WSG"                                <<< 'USER_UID=1000'
# The argv assignment still wins over a hostile MAKEFLAGS when it IS the effective one.
envs=("${WS[@]}" MAKEFLAGS="WORKSPACE=$WH/evil") args=(run-java "WORKSPACE=$WH/proj") not='/evil'
post='grep -qxF "ARG=type=bind,src=$WHR/proj,dst=$WHR/proj" <<< "$out"'
case_ ws-argv-beats-makeflags   pass "$WSG"                                <<< 'USER_UID=1000'
# A parent make that got WORKSPACE on ITS command line (so the sub-make's MAKEFLAGS
# carries it too) and passes it on the sub-make's argv: honoured.
printf '__outer:\n\t@$(MAKE) -s -f Makefile run-java WORKSPACE=$(WORKSPACE)\n' > "$tmp/outer.mk"
envs=("${WS[@]}") args=(-f outer.mk __outer "WORKSPACE=$WH/proj") not='ignored'
post='grep -qxF "ARG=type=bind,src=$WHR/proj,dst=$WHR/proj" <<< "$out"'
case_ ws-parent-make-argv       pass "$WSG"                                <<< 'USER_UID=1000'
# An environment VALUE holding a newline and a fake MAKEFLAGS= line cannot hide the
# real argv (cmdline is read NUL-separated).
envs=("${WS[@]}" FOO=$'x\nMAKEFLAGS=-s WORKSPACE=/nope') args=(run-java "WORKSPACE=$WH/proj")
post='has_seq ws-run-java 4 "${WS_SEQ[@]}"' not='ignored'
case_ ws-env-newline-not-argv   pass "$WSG"                                <<< 'USER_UID=1000'
# The resolved path is checked again right before docker run: a symlink repointed in
# between (here during the image inspect) is refused. Narrows the window, not closes it.
ln -sfn "$WH/proj" "$WH/swl"
envs=("${WS[@]}" STUB_SWAP_LINK="$WH/swl" STUB_SWAP_TO="$WH/proj2") args=(run-java "WORKSPACE=$WH/swl")
not='^ARG=run$'
case_ ws-symlink-swapped        fail '^ERROR: WORKSPACE: now resolves to another directory than the one checked \(a symlink changed\); run again$' <<< 'USER_UID=1000'
# The command line still wins over an unrelated MAKEFLAGS in the environment.
envs=("${WS[@]}" MAKEFLAGS=s) args=(run-java "WORKSPACE=$WH/proj") post='has_seq ws-run-java 4 "${WS_SEQ[@]}"'
case_ ws-makeflags-unrelated    pass "$WSG"                                <<< 'USER_UID=1000'
# Refusals: each names WORKSPACE only (never its value), before docker run; the
# path refusals need nothing from the image, so they run before the inspect.
WSNO='^ARG=run$'
WSPRE='[ "$(ncalls image)" = 0 ] && [ "$(ncalls run)" = 0 ]'
ws_refuse() {  # ws_refuse NAME VALUE REASON-REGEX [POST]
    envs=("${WS[@]}") args=(run-java "WORKSPACE=$2") not="$WSNO" post="${4:-$WSPRE}"
    case_ "$1" fail "$3" <<< 'USER_UID=1000'
}
WSREL='^ERROR: WORKSPACE: must be an absolute path: use WORKSPACE="\$PWD" or WORKSPACE=\$HOME/<dir> \(zsh does not expand ~ after =\)$'
ws_refuse ws-relative        proj              "$WSREL"
# shellcheck disable=SC2088  # the literal ~ is the point: make never expands it
ws_refuse ws-tilde-literal   '~/proj'          "$WSREL"
ws_refuse ws-missing         "$WH/nope"        '^ERROR: WORKSPACE: not an existing directory$'
ws_refuse ws-regular-file    "$WH/file"        '^ERROR: WORKSPACE: not an existing directory$'
ws_refuse ws-home-itself     "$WH"             '^ERROR: WORKSPACE: is your home directory itself; give a project directory below it$'
ws_refuse ws-home-via-dotdot "$WH/proj/.."     '^ERROR: WORKSPACE: is your home directory itself'
ws_refuse ws-home-parent     "$tmp"            '^ERROR: WORKSPACE: is a parent of your home directory; give a project directory below your home$'
ws_refuse ws-root            /                 '^ERROR: WORKSPACE: is a parent of your home directory'
ws_refuse ws-hidden-ssh      "$WH/.ssh/x"      '^ERROR: WORKSPACE: is in a hidden directory of your home \(~/\.ssh, ~/\.gnupg, ~/\.config, \.\.\.\); give a project directory$'
ws_refuse ws-outside-home    "$tmp/outside"    '^ERROR: WORKSPACE: is outside your home directory; only projects below your home are supported$'
ws_refuse ws-comma           "$WH/a,b"         '^ERROR: WORKSPACE: may not contain , or " \(docker --mount syntax\); rename the directory$'
ws_refuse ws-dquote          "$WH/d\"q"        '^ERROR: WORKSPACE: may not contain , or " \(docker --mount syntax\); rename the directory$'
ws_refuse ws-symlink-to-space "$WH/lsp"        '^ERROR: WORKSPACE: resolves \(through a symlink\) to a path with whitespace, a glob character, , or "; rename the directory$'
ws_refuse ws-space           "$WH/sp ace"      "^ERROR: WORKSPACE: a host path for run-\\* $HP" '[ ! -e "$DLOG" ]'
ws_refuse ws-glob            "$WH/pro*"        "^ERROR: WORKSPACE: a host path for run-\\* $HP" '[ ! -e "$DLOG" ]'
ws_refuse ws-newline         "$WH/a"$'\n'"b"   "^ERROR: WORKSPACE: a host path for run-\\* $HP" '[ ! -e "$DLOG" ]'
# The image user's home (/home/<DEV_USER>), which the mount would hide: reachable only
# when the host home is above it, so HOME=/home here (read-only: nothing is written
# there) and the stub's DEV_USER is an existing directory of /home.
# Where /home is itself a symlink (or has no user directory) the case cannot be built:
# it is skipped with the reason printed, not counted.
wsu="$(find /home -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | grep -E '^[a-z_][a-z0-9_-]*$' | head -n 1 || true)"
if [ "$(realpath -e /home 2>/dev/null || true)" != /home ] || [ -z "$wsu" ] || [ "$(realpath -e "/home/$wsu" 2>/dev/null || true)" != "/home/$wsu" ]; then
    printf '  %-30s SKIP: /home is a symlink or has no plain /home/<user> directory here\n' ws-image-home
else
    envs=("${STUB[@]}" HOME=/home STUB_DEVUSER="$wsu") args=(run-java "WORKSPACE=/home/$wsu") not="$WSNO"
    post='[ "$(ncalls image)" = 2 ]'
    case_ ws-image-home             fail "^ERROR: WORKSPACE: overlaps /home/$wsu, the home of the image user: .*make build-java USER_NAME=<name>\$" <<< 'USER_UID=1000'
fi

# --- run-* pulls an ABSENT image (image ls -q prints nothing, rc 0), once, never a present one --
# (The present-image half is the global invariant in case_: zero pulls in every case
# without STUB_ABSENT.) A pull goes `docker pull -- REF`, its output and docker's own
# error on stderr, BEFORE the secret dir exists (GITHUB_PAT exported in the pull
# cases; the stub flags SECDIR-AT-PULL); then exactly one inspect, and run starts the
# id it returned. Call order: image ls, [pull,] image inspect, run.
ABSENT=(STUB_ABSENT=1)
JREF="ghcr.io/example-owner/docker-ubuntu-java:$UBV"
PULLED_ID="sha256:$(printf 'fedcba9876543210%.0s' 1 2 3 4)"
# shellcheck disable=SC2034  # JDIG is read by the eval'd post check
JDIG="ghcr.io/example-owner/docker-ubuntu-java@sha256:$(printf 'ab%.0s' $(seq 32))"
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULLED_ID="$PULLED_ID" STUB_DIGEST="$JDIG" GITHUB_PAT=x) args=(run-java) not='SECDIR-AT-PULL'
post='[ "$(argv_of pull)" = "$(printf "pull\037--\037%s\037" "$JREF")" ] && [ "$(verbs)" = "image:ls pull image:inspect run " ] &&
      [ "$(tail -n 2 <<< "$out" | tr "\n" " ")" = "ARG=$PULLED_ID ARG=bash " ] && grep -qxF "run: pulled $JDIG" <<< "$out"'
case_ pull-absent-ok            pass "^run: $JREF is not local; pulling it\$" <<< 'USER_UID=1000'
PF="^ERROR: docker pull $JREF failed \\(docker's error is above\\); build it locally: make build-java\$"
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULL_RC=1 GITHUB_PAT=x) args=(run-java) not='^ARG=run$|not published|SECDIR-AT-PULL'
post='[ "$(verbs)" = "image:ls pull " ] && ! compgen -G "$tmp/rt/docker-ubuntu.*" >/dev/null &&
      grep -q "linux/amd64 only" <<< "$out" && grep -q "docker logout ghcr\.io" <<< "$out" &&
      grep -q "REGISTRY_OWNER=andriykalashnykov" <<< "$out"'
case_ pull-absent-fails         fail "$PF"                                <<< 'USER_UID=1000'
# The upstream owner itself gets no "use the upstream images" hint.
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULL_RC=1) args=(run-java REGISTRY_OWNER=andriykalashnykov) not='REGISTRY_OWNER=andriykalashnykov|^ARG=run$'
case_ pull-fails-upstream-owner fail 'build it locally: make build-java$'  <<< 'USER_UID=1000'
# A pull that "succeeds" but leaves nothing to inspect: the cannot-resolve error, one pull.
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULL_NOMARK=1) args=(run-java) not='^ARG=run$'
post='[ "$(verbs)" = "image:ls pull image:inspect " ]'
case_ pull-ok-still-absent      fail "^ERROR: cannot resolve image .*docker-ubuntu-java.* to an image id.*make build-java" <<< 'USER_UID=1000'
# A pull whose own error is docker's (shown, not silenced); never guesses "not published".
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULL_RC=1 STUB_PULL_ERR='Error response from daemon: denied')
args=(run-java) not='not published|^ARG=run$' post='grep -qE "$PF" <<< "$out"'
case_ pull-error-shown          fail '^Error response from daemon: denied$'  <<< 'USER_UID=1000'
# Daemon down: image ls fails, so absence is NOT proven: docker's error, one ERROR
# line, no "is not local", no pull, no inspect, no run.
DD='Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?'
envs=("${STUB[@]}" STUB_LS_RC=1 STUB_LS_ERR="$DD") args=(run-java) not='is not local|pulling|^ARG=run$'
post='[ "$(verbs)" = "image:ls " ] && grep -qxF "$DD" <<< "$out"'
case_ ls-daemon-down            fail "^ERROR: docker image ls failed \\(docker's error is above\\): is the Docker daemon running\\?\$" <<< 'USER_UID=1000'
# podman-docker: a PRESENT image must not read as absent (podman rejects `println .Id`).
envs=("${STUB[@]}" STUB_PODMAN=1 STUB_ID="${GOOD_ID#sha256:}") args=(run-base) not='is not local|pulling'
post='[ "$(verbs)" = "image:ls image:inspect run " ] && [ "$(tail -n 2 <<< "$out" | tr "\n" " ")" = "ARG=${GOOD_ID#sha256:} ARG=bash " ]'
case_ podman-present-no-pull    pass "^ARG=${GOOD_ID#sha256:}\$"          <<< 'USER_UID=1000'
# ls says present, inspect then fails: the hard refusal, never a pull.
envs=("${STUB[@]}" STUB_INSPECT_RC=1) args=(run-base) not='is not local|^ARG=run$'
post='[ "$(verbs)" = "image:ls image:inspect " ]'
case_ ls-present-inspect-fails  fail 'ERROR: cannot resolve image .* to an image id' <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_ID=not-an-id) args=(run-base) not='^ARG=run$'
post='[ "$(ncalls pull)" = 1 ]'
case_ pull-then-non-id          fail 'ERROR: cannot resolve image .* to an image id' <<< 'USER_UID=1000'
envs=("${STUB[@]}" STUB_ID=not-an-id) args=(run-base) not='^ARG=run$' post='[ "$(ncalls pull)" = 0 ]'
case_ present-non-id-no-pull    fail 'ERROR: cannot resolve image .* to an image id' <<< 'USER_UID=1000'
# go is in PUBLISHED_IMAGES: a failed pull offers the upstream namespace for it too.
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULL_RC=1) args=(run-go) not='^ARG=run$'
post='grep -qxF "  hint: or use the upstream images: make run-go REGISTRY_OWNER=andriykalashnykov" <<< "$out"'
case_ pull-fails-go-upstream    fail "^ERROR: docker pull .*docker-ubuntu-go.* failed .*make build-go\$" <<< 'USER_UID=1000'
# Every refusal that needs nothing from the image runs before the inspect: no image
# call, no pull, with the image absent.
NOIMG='[ "$(ncalls image)" = 0 ] && [ "$(ncalls pull)" = 0 ]'
envs=("${STUB[@]}" "${ABSENT[@]}" DOCKER_SOCKET=yes) args=(run-base) post="$NOIMG"
case_ prepull-optin-bad         fail "^ERROR: DOCKER_SOCKET: $OB"         <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" DOCKER_SOCKET=1 DOCKER_NESTED=1) args=(run-base) post="$NOIMG"
case_ prepull-dsock-dnested     fail '^ERROR: DOCKER_SOCKET=1 and DOCKER_NESTED=1' <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" PODMAN_SOCKET=1 PODMAN_NESTED=1) args=(run-base) post="$NOIMG"
case_ prepull-psock-pnested     fail '^ERROR: PODMAN_SOCKET=1 and PODMAN_NESTED=1' <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" DOCKER_NESTED=1 DOCKERD_WAIT_SECONDS=abc) args=(run-base) post="$NOIMG"
case_ prepull-dws-bad           fail "$DW"                                <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" DOCKER_SOCKET=1 DOCKER_SOCKET_PATH="$tmp/s/regular") args=(run-base) post="$NOIMG"
case_ prepull-dsock-regular     fail "^ERROR: DOCKER_SOCKET_PATH .*regular: $NS" <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" PODMAN_SOCKET=1 XDG_RUNTIME_DIR=) args=(run-base) post="$NOIMG"
case_ prepull-psock-no-xdg      fail 'XDG_RUNTIME_DIR is empty'           <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" DOCKER_SOCKET=1 STUB_SECOPTS='[]' STUB_INFO_RC=1) args=(run-base) post="$NOIMG"
case_ prepull-docker-info-fails fail "$DI"                                <<< 'USER_UID=1000'
# Pulled, but the published image lacks the nested marker: refused after the pull,
# without the useless "pull a newer one" / "docker pull" advice.
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_NESTED= DOCKER_NESTED=1) args=(run-base) not='pull a newer one|docker pull --|^ARG=run$'
post='[ "$(ncalls pull)" = 1 ]'
case_ pulled-no-nested-marker   fail "^ERROR: DOCKER_NESTED=1: the published image .* has no DEV_NESTED_OPTINS=1; build it locally: make build-base$SEE" <<< 'USER_UID=1000'
# A present image from an older base (no DEV_*): the exact pull command and build target.
envs=("${STUB[@]}" STUB_NODEV=1) args=(run-base) not='^ARG=run$'
case_ present-old-base          fail "^ERROR: cannot read DEV_UID/DEV_GID/DEV_USER from image .*: rebuild it \\(make build-base\\) or update it: docker pull -- ghcr\\.io/example-owner/docker-ubuntu-base:$UBV\$" <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_NODEV=1) args=(run-base) not='^ARG=run$|docker pull --'
case_ pulled-old-base           fail '^ERROR: cannot read DEV_UID/DEV_GID/DEV_USER from the published image .*; build it locally: make build-base$' <<< 'USER_UID=1000'
# A hostile image name is ONE literal word after `--` in the pull, and runs nothing.
# shellcheck disable=SC2034  # H_JIMG is read by the eval'd post check
H_JIMG="a b'c\$(touch pwned)"
envs=("${STUB[@]}" "${ABSENT[@]}" STUB_PULL_RC=1) args=(run-java "IMAGE_JAVA_NAME=a b'c\$(touch pwned)")
post='[ ! -e "$tmp/pwned" ] && [ "$(argv_of pull)" = "$(printf "pull\037--\037%s\037" "$H_JIMG")" ]'
case_ pull-hostile-name         fail 'build it locally: make build-java$'  <<< 'USER_UID=1000'
# Pull progress (stdout of docker pull) goes to stderr: run-*'s stdout carries only
# what the container prints (here the stub run's ARG= lines).
n=$((n + 1)); rm -f "$DLOG" "$tmp/pulled"
cp "$here/.env.example" "$tmp/.env.example"; printf 'USER_UID=1000\n' > "$tmp/.env"
pso="$(cd "$tmp" && env -i PATH="$PATH" HOME="$HOME" "${STUB[@]}" "${ABSENT[@]}" make -s run-java 2>/dev/null)"; psrc=$?
if [ "$psrc" -eq 0 ] && ! grep -q 'stub pull progress' <<< "$pso" && [ "$(ncalls pull)" = 1 ] && grep -qx 'ARG=bash' <<< "$pso"; then
    printf '  %-30s %s OK\n' pull-progress-not-stdout pass
else
    printf '  %-30s WRONG: rc=%s pulls=%s stdout: %s\n' pull-progress-not-stdout "$psrc" "$(ncalls pull)" "$(head -3 <<< "$pso" | tr '\n' ' ')"
    fails=$((fails + 1))
fi
# Parse and dry-run ask docker nothing, image absent or not.
envs=("${STUB[@]}" "${ABSENT[@]}") args=(help) post='[ ! -e "$DLOG" ]'
case_ pull-help-zero-calls      pass 'check-env[^ ]* +[^ ]* - Check'       <<< 'USER_UID=1000'
envs=("${STUB[@]}" "${ABSENT[@]}") args=(-n run-java) post='[ ! -e "$DLOG" ]'
case_ pull-dry-run-zero-calls   pass 'docker pull --'                      <<< 'USER_UID=1000'

# --- REGISTRY_OWNER comes from the Makefile's own checkout, not make's cwd ---------
# `make -f <repo>/Makefile` run from another project (another GitHub owner).
mkdir -p "$tmp/other"
if ! { git -C "$tmp/other" init -q && git -C "$tmp/other" remote add origin https://github.com/other-owner/project.git; }; then
    echo "harness: cannot create the other-owner repo" >&2; exit 2
fi
dir=other args=(-f ../Makefile -f ../probe.mk __owner) not='other-owner'
case_ owner-from-makefile-dir   pass '^OWNER=\[example-owner\]$'         <<< 'USER_UID=1000'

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

# Does main.yml's `docs:` paths filter cover a repo path? Modelled as
# dorny/paths-filter's picomatch, NOT as bash `case` (whose `*` crosses `/`): only
# an exact path, or PREFIX/** with the path under PREFIX/, is evaluated; any other
# glob shape fails closed. The block is the `docs:` key at the indentation the
# `filters:` block uses (`filters: |`, or `filters: &anchor |` as main.yml's
# attempt-1 paths-filter step defines it for attempt 2), up to the first non-blank, non-comment line indented no
# deeper than that key. Entries may be '..', ".." or bare, with a trailing comment.
see_filter_verdict() {  # $1 = workflow file, $2 = repo path; prints "" if matched, else the reason
    local see_in_filter=0 see_msg='' see_nlist=0 see_nparsed=0 see_key_ind see_block l r g
    if grep -E '^[[:space:]]*["'\'']?predicate-quantifier["'\'']?[[:space:]]*:' "$1" >/dev/null 2>&1; then
        printf '%s\n' "cannot evaluate: predicate-quantifier is set (only the default 'some' is modelled)"
        return 0
    fi
    see_key_ind="$(awk '/^[[:space:]]*filters:[[:space:]]*(&[A-Za-z0-9_-]+[[:space:]]+)?\|/{f=1;next} f&&/^[[:space:]]*[A-Za-z_-]+:[[:space:]]*(#.*)?$/{match($0,/^ */);print RLENGTH;exit}' "$1" 2>/dev/null || true)"
    see_block="$(awk -v k="${see_key_ind:-0}" '
        function ind(s) { match(s, /^ */); return RLENGTH }
        f { if ($0 ~ /^[[:space:]]*(#.*)?$/) next; if (ind($0) <= k) f = 0; else { print; next } }
        !f && ind($0) == k && $0 ~ /^[[:space:]]*docs:[[:space:]]*(#.*)?$/ { f = 1 }
    ' "$1" 2>/dev/null || true)"
    while IFS= read -r l; do
        [[ "$l" =~ ^[[:space:]]*-[[:space:]]+(.*)$ ]] || continue
        see_nlist=$((see_nlist + 1))
        r="${BASH_REMATCH[1]}"
        if [[ "$r" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]] || [[ "$r" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]] \
            || [[ "$r" =~ ^([^[:space:]\'\"#][^[:space:]]*)[[:space:]]*(#.*)?$ ]]; then
            g="${BASH_REMATCH[1]}"
        else
            continue
        fi
        see_nparsed=$((see_nparsed + 1))
        if [[ "$g" == *[\*\?\[\{]* ]]; then
            if [[ "$g" == */'**' && "${g%/\*\*}" != *[\*\?\[\{]* ]]; then
                case "$2" in "${g%/\*\*}"/*) see_in_filter=1 ;; esac
            else
                see_msg="cannot evaluate glob $g (only exact paths and PREFIX/** are modelled)"
                break
            fi
        elif [ "$g" = "$2" ]; then
            see_in_filter=1
        fi
    done <<< "$see_block"
    if [ -z "$see_msg" ] && [ "$see_nlist" -gt 0 ] && [ "$see_nparsed" -eq 0 ]; then
        see_msg="no parsable entries in docs: filter"
    elif [ -z "$see_msg" ] && [ "$see_nlist" -eq 0 ]; then
        see_msg="no docs: filter block found in $1"
    fi
    if [ -n "$see_msg" ]; then printf '%s\n' "$see_msg"; elif [ "$see_in_filter" -ne 1 ]; then printf 'no entry matches %s\n' "$2"; fi
}

# OPTIN_SEE ("; see FILE: HEADING") must name a file of this repo that has that
# heading, or every opt-in refusal sends the reader nowhere. The value is read from
# make itself (a bare copy of the Makefile, env -i: no .env, no caller env), and a
# `#` line inside a ``` or ~~~ fence is not a heading.
n=$((n + 1))
mkdir -p "$tmp/see" && cp "$here/Makefile" "$tmp/see/"
see_line="$(cd "$tmp/see" && env -i PATH="$PATH" HOME="$HOME" make -s --no-print-directory -f Makefile \
    --eval '__see:;@printf "%s\n" "$(OPTIN_SEE)"' __see 2>/dev/null || true)"
see_val="${see_line#; see }"
see_file="${see_val%%: *}"
see_head="${see_val#*: }"
# The file must also be in main.yml's `docs:` paths filter, or a docs-only change
# that deletes the heading skips static-check and this case never runs on it.
see_wf="$here/.github/workflows/main.yml"
see_why="$(see_filter_verdict "$see_wf" "$see_file")"
if [ -n "$see_why" ]; then
    printf '  %-30s WRONG: OPTIN_SEE file [%s]: %s (docs: filter of %s)\n' optin-see-heading-exists "$see_file" "$see_why" ".github/workflows/main.yml"
    fails=$((fails + 1))
elif [ -n "$see_line" ] && [ "$see_val" != "$see_line" ] && [ "$see_file" != "$see_val" ] && [ -n "$see_head" ] \
    && [ -f "$here/$see_file" ] \
    && awk '/^[[:space:]]*(```|~~~)/{f=!f; next} !f' "$here/$see_file" | grep -E '^#{1,6} ' | sed -E 's/^#{1,6} +//' \
        | grep -xF -- "$see_head" >/dev/null; then
    printf '  %-30s %s OK (%s: %s; in docs: filter)\n' optin-see-heading-exists pass "$see_file" "$see_head"
else
    printf '  %-30s WRONG: OPTIN_SEE names file [%s] heading [%s]; no such heading there\n' optin-see-heading-exists "$see_file" "$see_head"
    fails=$((fails + 1))
fi

# RED-proofs of the filter model, on fixture workflows. The filter keys sit at
# indent $see_ki (default 12, as in main.yml; one case uses 8) with entries 2 deeper:
# each case is the expected verdict (regex, "^$" = covered) or the exact reason.
see_ki=12
see_fx() {  # $1 = case name, $2 = path, $3 = expected verdict (regex, "^$" = covered), rest = docs: block lines
    local name="$1" path="$2" want="$3" got k e
    shift 3
    k="$(printf '%*s' "$see_ki" '')"; e="$(printf '%*s' "$((see_ki + 2))" '')"
    { printf 'jobs:\n  changes:\n    steps:\n      - with:\n%*sfilters: |\n%simages:\n%s- base/**\n%sdocs:\n' "$((see_ki - 2))" '' "$k" "$e" "$k"
      printf '%s\n' "$@"
      printf '%sconfig:\n%s- Makefile\n' "$k" "$e"; } > "$tmp/see-fx.yml"
    got="$(see_filter_verdict "$tmp/see-fx.yml" "$path")"
    n=$((n + 1))
    if [[ "$got" =~ $want ]]; then
        printf '  %-30s %s OK (%s)\n' "$name" pass "${got:-covered}"
    else
        printf '  %-30s WRONG: want /%s/, got [%s]\n' "$name" "$want" "$got"
        fails=$((fails + 1))
    fi
}
see_fx see-fx-star-no-cross    docs/sub/x.md '^cannot evaluate glob docs/\*' "              - 'docs/*'"
see_fx see-fx-double-quoted    docs/x.md     '^$' '              - "docs/**"'
see_fx see-fx-comment          docs/x.md     '^$' '              - docs/**  # c'
see_fx see-fx-exact            docs/x.md     '^$' "              - 'docs/x.md'"
see_fx see-fx-prefix-miss      other/x.md    '^no entry matches' "              - 'docs/**'"
see_fx see-fx-brace-closed     docs/x.md     '^cannot evaluate glob docs/\{' "              - 'docs/{a,b}/**'"
see_fx see-fx-unparsable       docs/x.md     '^no parsable entries in docs: filter$' '              - "docs/**' '              - !!str x y'
see_fx see-fx-block-ends       docs/x.md     '^$' "              - 'a/**'" "            # comment at the key's indent does not end it" "              - 'docs/**'"
see_ki=8
see_fx see-fx-key-indent-8     docs/x.md     '^$' "          - 'docs/**'"
see_ki=12
see_fx see-fx-quantifier       docs/x.md     '^cannot evaluate: predicate-quantifier is set' "              - 'docs/**'" "          predicate-quantifier: 'every'"
see_fx see-fx-quantifier-quoted docs/x.md     '^cannot evaluate: predicate-quantifier is set' "              - 'docs/**'" "          \"predicate-quantifier\": every"

# The no-pull invariant must have looked at the present-image run cases, not at none.
n=$((n + 1))
if [ "$present_runs" -ge 50 ]; then
    printf '  %-30s %s OK (%s cases inspected a present image)\n' present-image-never-pulled pass "$present_runs"
else
    printf '  %-30s WRONG: only %s cases inspected a present image (floor 50)\n' present-image-never-pulled "$present_runs"
    fails=$((fails + 1))
fi
# A caller's GIT_DIR/GIT_WORK_TREE (a linked worktree's gitdir + a copy) must not let this
# script's fixture `git init` rewrite the caller's shared config (core.worktree). Positive
# control: the redirect really is live (rev-parse --git-dir answers the worktree gitdir).
gx="$(mktemp -d)"
git -C "$gx" init -q main && git -C "$gx/main" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m t \
    && git -C "$gx/main" worktree add -q "$gx/wt" -b gx-wt && mkdir -p "$gx/copy"
gx_gd="$gx/main/.git/worktrees/wt"
gx_live="$(GIT_DIR="$gx_gd" GIT_WORK_TREE="$gx/copy" git rev-parse --git-dir 2>&1)"
gx_out="$(GIT_DIR="$gx_gd" GIT_WORK_TREE="$gx/copy" "$here/scripts/check-env-test.sh" --setup-only 2>/dev/null)"
gx_rc=$?
gx_wt="$(git config --file "$gx/main/.git/config" --get core.worktree 2>&1 || true)"
n=$((n + 1))
if [ "$gx_live" = "$gx_gd" ] && [ "$gx_rc" -eq 0 ] \
    && [ "$gx_out" = https://github.com/example-owner/docker-ubuntu.git ] && [ -z "$gx_wt" ]; then
    printf '  %-30s %s OK (redirect live; shared config core.worktree unset)\n' git-env-immune pass
else
    printf '  %-30s WRONG: live=[%s] rc=%s origin=[%s] core.worktree=[%s]\n' git-env-immune "$gx_live" "$gx_rc" "$gx_out" "$gx_wt"
    fails=$((fails + 1))
fi
echo "CHECK-ENV-TEST: $((n - fails)) passed, $fails failed (of $n)"
[ "$fails" -eq 0 ]
