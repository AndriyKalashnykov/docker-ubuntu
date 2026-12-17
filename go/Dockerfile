# check=skip=InvalidDefaultArgInFrom
# ^ parser directive: keep it in the leading directive block (line 1; a blank or comment line
#   above it disables it). ARG BASE_IMAGE has no default on purpose (below); the skip is file-wide.
# https://hub.docker.com/_/ubuntu/

# renovate: datasource=docker depName=ubuntu versioning=ubuntu
ARG UBUNTU_VERSION="26.04"

# The base image to build on, WITHOUT an owner default: the Makefile and CI pass
# <registry>/<owner>/docker-ubuntu-base, so a fork builds on its own base, never
# silently on upstream's. A bare `docker build` without it fails loudly.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}:${UBUNTU_VERSION}

# Fail fast on a base that does not record the image user (an older or foreign
# base): `USER $DEV_USER` would silently become root and every path /home//.
RUN if [ -z "${DEV_USER:-}" ] || [ -z "${DEV_UID:-}" ] || [ -z "${DEV_GID:-}" ]; then \
        echo "ERROR: base image lacks DEV_USER/DEV_UID/DEV_GID; build it first: make build-base" >&2; exit 1; \
    fi

ARG IMAGE_LABEL="docker-ubuntu-go"

ENV DEBIAN_FRONTEND=noninteractive
ENV TERM=xterm
ENV TZ=America/New_York

LABEL stage=$IMAGE_LABEL

# apt-retry (from base): retries the step while an Ubuntu mirror is mid-publish.
RUN . /usr/local/lib/docker-ubuntu/apt-retry.sh \
    && until { sudo apt-get update && sudo apt-get install -y --no-install-recommends postgresql postgresql-contrib postgresql-client; } \
       >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done \
    && apt_retry_done \
    && sudo apt-get autoremove -y && sudo apt-get autoclean && sudo apt-get clean \
    && sudo rm -rf /var/lib/apt/lists/* /tmp/* /var/cache/apt

# Named user so Docker loads supplementary groups (sudo, docker).
USER $DEV_USER
WORKDIR /home/$DEV_USER
SHELL ["/bin/bash", "-c"]

# Go settings every process needs (`docker run go go build` too, so ENV, not a
# profile file): the pinned Go is the toolchain (no silent download of another
# one from a go.mod `toolchain` line; override per run with GOTOOLCHAIN=auto);
# `go install` binaries go to ~/go/bin, which survives Go version bumps (mise
# would otherwise point GOBIN into its per-version install dir). No GOFLAGS:
# `-mod=mod` (the old profile's) breaks every go.work workspace.
ENV GOTOOLCHAIN=local \
    MISE_GO_SET_GOBIN=false \
    GOBIN="/home/$DEV_USER/go/bin" \
    PATH="/home/$DEV_USER/go/bin:$PATH"

# Go toolchain + Go dev CLIs + kubebuilder + goreleaser via mise.
# Installed as a GLOBAL config fragment (~/.config/mise/conf.d/), merged with the base
# image's global config, so the tools resolve from ANY working directory. A LOCAL
# ~/.mise.toml is only read when the cwd is under $HOME, so `docker run -w /workspace`
# would find no go toolchain (scripts/smoke-image.sh runs from /tmp to catch that).
COPY --chown=$DEV_UID:$DEV_GID .mise.toml /home/$DEV_USER/.config/mise/conf.d/go.toml
# The same RUN deletes what the compile-from-source `go:` tools leave behind and the
# image never needs (measured: module cache 1.1 GB, build cache 730 MB) and mise's
# download archives (see base/Dockerfile), then re-creates the empty, user-owned
# ~/go/pkg/mod (a volume mount point, see README).
# `mise install` is retried (3 attempts, 20 then 40 s apart) only on a network error
# in its output: the `go:` tools are `go install`ed, and go fetches modules from
# GOPROXY single-shot (measured, go 1.27.5: one connection reset -> `Get "<url>":
# EOF`, exit 1, no second request), while mise's own downloads already retry
# (http_retries=3). The patterns are network forms only: an EOF only as the answer
# to a `Get "<url>"` (a parse error's "unexpected EOF" is not one), `connection
# reset`, `i/o timeout`, `TLS handshake timeout`, a failed DNS lookup, or a 502/503/
# 504 status word; a compile error or a bad pin has none and fails at once. Each
# attempt is bounded (timeout 900 s, then KILL 30 s later: a hung module fetch would
# otherwise hold the build until the job timeout), and a bounded-out attempt (rc 124
# or 137) is retried too. Constants for the image build, not tunables (as
# apt-retry's): worst case 3 x 930 + 20 + 40 = 2850 s.
RUN mise trust "/home/$DEV_USER/.config/mise/conf.d/go.toml" \
    && for i in 1 2 3; do \
         rc=0; timeout --kill-after=30 900 mise install --yes > /tmp/mise-install.log 2>&1 || rc=$?; \
         cat /tmp/mise-install.log; \
         if [ "$rc" -eq 0 ]; then break; fi; \
         if [ "$i" -eq 3 ] || { [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] \
              && ! grep -qE 'Get "[^"]*": (unexpected )?EOF|connection reset by peer|i/o timeout|TLS handshake timeout|no such host|[Tt]emporary failure in name resolution|(^|[^0-9])50[234] (Bad Gateway|Service Unavailable|Gateway Time-?out)' /tmp/mise-install.log; }; then \
           echo "mise install failed (attempt $i/3, exit $rc), not retrying" >&2; rm -f /tmp/mise-install.log; exit 1; \
         fi; \
         echo "mise install: network error or timeout (exit $rc) on attempt $i/3; retrying in $((i * 20))s" >&2; sleep $((i * 20)); \
       done \
    && rm -f /tmp/mise-install.log && mise reshim \
    && mise exec go -- go clean -cache -modcache \
    && rm -rf "/home/$DEV_USER/.cache/mise/downloads-cas" \
    && mkdir -p "/home/$DEV_USER/go/bin" "/home/$DEV_USER/go/pkg/mod"

# CMD and the exec-form ENTRYPOINT are inherited from base.
