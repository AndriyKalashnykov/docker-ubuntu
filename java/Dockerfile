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

ARG IMAGE_LABEL="docker-ubuntu-java"

ENV DEBIAN_FRONTEND=noninteractive
ENV TERM=xterm
ENV TZ=America/New_York

LABEL stage=$IMAGE_LABEL

# Named user so Docker loads supplementary groups (sudo, docker).
USER $DEV_USER
SHELL ["/bin/bash", "-c"]
WORKDIR /home/$DEV_USER

# Per-image profile drop-ins (Gradle defaults); the shared profile, git/SSH config
# and runtime credentials come from base.
COPY --chown=$DEV_UID:$DEV_GID ./profile/ /home/$DEV_USER/
# Modes independent of the builder's umask; ~/.m2 pre-created as the user, so a named
# volume mounted there starts out user-owned (Docker copies the image dir's owner).
RUN chmod -R go-w "/home/$DEV_USER/.gradle" && mkdir -p "/home/$DEV_USER/.m2/repository"

# JVM stack (java/maven/gradle) via mise — replaces SDKMAN.
# Installed as a GLOBAL config fragment (~/.config/mise/conf.d/), merged with the base
# image's global config, so the tools resolve from ANY working directory. A LOCAL
# ~/.mise.toml is only read when the cwd is under $HOME, so `docker run -w /workspace`
# would find no java toolchain (scripts/smoke-image.sh runs from /tmp to catch that).
COPY --chown=$DEV_UID:$DEV_GID .mise.toml /home/$DEV_USER/.config/mise/conf.d/java.toml
# Same RUN removes mise's download archives (see base/Dockerfile).
RUN mise trust "/home/$DEV_USER/.config/mise/conf.d/java.toml" && mise install --yes && mise reshim \
    && rm -rf "/home/$DEV_USER/.cache/mise/downloads-cas"

# CMD and the exec-form ENTRYPOINT are inherited from base.
