#!/bin/bash
#
# Container entrypoint hook, SOURCED by the image ENTRYPOINT before the command
# (every image inherits it from base). It must leave no state behind in the
# user's shell except the intended env: no umask change, no cwd change, no stray
# variables, no output on stdout (stdout belongs to the user's command).
#
# 1) mise: tools on PATH with their env (JAVA_HOME, GOROOT, ...) in every shell.
# 2) Runtime identity and credentials, by scripts/setup-credentials.sh (see its
#    header for every input). Nothing is baked into any image; secrets and keys
#    live under /run/docker-ubuntu (a private tmpfs `make run-*` mounts, 0700).

if command -v mise >/dev/null 2>&1; then
    eval "$(mise activate bash --shims)"
    eval "$(mise env -s bash 2>/dev/null)"
fi

# By absolute path (as the ENTRYPOINT finds this file), so `-e HOME=...` cannot skip it.
if [ -n "${DEV_USER:-}" ] && [ -x "/home/$DEV_USER/scripts/setup-credentials.sh" ]; then
    # A child process, so nothing it sets (umask, variables) leaks into this shell;
    # its messages go to stderr.
    "/home/$DEV_USER/scripts/setup-credentials.sh" 1>&2 || echo "entry.sh: credential setup reported a problem (see above)" >&2
fi
# 3) DOCKER_NESTED=1 (make run-* sets it with --privileged): start dockerd inside.
#    A child, messages on stderr only; a failure is reported, never fatal.
if [ "${DOCKER_NESTED:-}" = 1 ] && [ -n "${DEV_USER:-}" ] && [ -x "/home/$DEV_USER/scripts/start-dockerd.sh" ]; then
    "/home/$DEV_USER/scripts/start-dockerd.sh" 1>&2 || echo "entry.sh: DOCKER_NESTED=1 but dockerd is not running (see above)" >&2
fi
# GNUPGHOME only once setup created it on the private tmpfs, ours and no symlink
# (it is not an image ENV: a container that skips this hook, e.g. `-u 0` or
# `--entrypoint`, would point gpg at a missing dir).
# defence in depth: unreachable from another uid while the setup gate holds (RT is 0700, ours); no smoke leg exercises it
if [ ! -L /run/docker-ubuntu ] && [ -O /run/docker-ubuntu ] \
   && [ ! -L /run/docker-ubuntu/gnupg ] && [ -d /run/docker-ubuntu/gnupg ] && [ -O /run/docker-ubuntu/gnupg ]; then
    export GNUPGHOME=/run/docker-ubuntu/gnupg
fi
# `go install` results (GOBIN, an image ENV in the go image) ahead of the mise shims
# that `mise activate --shims` just put first, as they are without this hook.
if [ -n "${GOBIN:-}" ]; then PATH="$GOBIN:$PATH"; fi
true
