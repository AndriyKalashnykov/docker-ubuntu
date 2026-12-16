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

ARG IMAGE_LABEL="docker-ubuntu-dotnet"

ENV DEBIAN_FRONTEND=noninteractive
ENV TERM=xterm
ENV TZ=America/New_York
# Dev-container defaults; override per run with `docker run -e VAR=...`.
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
ENV DOTNET_NOLOGO=1

LABEL stage=$IMAGE_LABEL

# Named user so Docker loads supplementary groups (sudo, docker).
USER $DEV_USER
SHELL ["/bin/bash", "-c"]
WORKDIR /home/$DEV_USER

# Per-image profile drop-ins (dotnet tab completion); the shared profile, git/SSH
# config and runtime credentials come from base.
COPY --chown=$DEV_UID:$DEV_GID ./profile/ /home/$DEV_USER/
# Modes independent of the builder's umask; ~/.nuget/packages pre-created as the user,
# so a named volume mounted there starts out user-owned.
RUN chmod -R go-w "/home/$DEV_USER/.bashrc.d" && mkdir -p "/home/$DEV_USER/.nuget/packages"

# ICU, installed explicitly: in base it is only a transitive dependency of gitg
# (via libgspell), so a base cleanup could drop it, and without it every managed
# `dotnet` command aborts ("Couldn't find a valid ICU package"). The soname tracks
# the Ubuntu release (26.04 = libicu78); bump it with UBUNTU_VERSION.
# apt-retry (from base): retries the step while an Ubuntu mirror is mid-publish.
RUN . /usr/local/lib/docker-ubuntu/apt-retry.sh \
    && until { sudo apt-get update && sudo apt-get install -y --no-install-recommends libicu78; } \
       >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done \
    && apt_retry_done \
    && sudo apt-get clean && sudo rm -rf /var/lib/apt/lists/*

# DOTNET_ROOT as an image ENV, not only via the ENTRYPOINT's `mise env`: `docker
# exec`, `--entrypoint bash -c` and CI `container:` steps skip the entrypoint, and a
# built app's native launcher (bin/.../<app>) needs DOTNET_ROOT to find the runtime.
# mise's dotnet backend uses an existing DOTNET_ROOT as the install root.
ENV DOTNET_ROOT="${MISE_DATA_DIR}/dotnet-root"
# `dotnet tool install -g` puts tools here; on PATH for every process.
ENV PATH="/home/$DEV_USER/.dotnet/tools:$PATH"

# .NET SDKs (supported major lines, side by side in DOTNET_ROOT) via mise, as a
# GLOBAL conf.d fragment so they resolve from any working directory. The base
# config.toml wins on a conflict, so this file may only ADD tools.
COPY --chown=$DEV_UID:$DEV_GID .mise.toml /home/$DEV_USER/.config/mise/conf.d/dotnet.toml
# --jobs 1: mise's dotnet backend downloads ONE shared dotnet-install.sh; parallel
# SDK installs raced on it in CI (2-vCPU runner: 11.0.101 failed "Permission denied"
# 173 ms in while 10.0.405 used the same script fine). Not reproduced locally (32
# cores, nor pinned to one CPU), so the race is inferred from the CI log; serial
# installs are safe either way, and only the SDKs install in this layer.
# Same RUN removes mise's download archives (see base/Dockerfile).
RUN mise trust "/home/$DEV_USER/.config/mise/conf.d/dotnet.toml" && mise install --yes --jobs 1 && mise reshim \
    && rm -rf "/home/$DEV_USER/.cache/mise/downloads-cas"

# CMD and the exec-form ENTRYPOINT are inherited from base.
