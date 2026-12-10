# https://hub.docker.com/_/ubuntu/

# renovate: datasource=docker depName=ubuntu versioning=ubuntu
ARG UBUNTU_VERSION="26.04"

FROM ghcr.io/andriykalashnykov/docker-ubuntu-base:$UBUNTU_VERSION

ARG USER_UID="1000"
ARG USER_GID="1000"
ARG USER_NAME="user"
ARG USER_EMAIL="user@test.com"
ARG IMAGE_LABEL="docker-ubuntu-dotnet"

ENV DEBIAN_FRONTEND=noninteractive
ENV TERM=xterm
ENV TZ=America/New_York
# Dev-container defaults; override per run with `docker run -e VAR=...`.
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
ENV DOTNET_NOLOGO=1

LABEL stage=$IMAGE_LABEL

# Named user so Docker loads supplementary groups (sudo, docker).
USER $USER_NAME
SHELL ["/bin/bash", "-c"]
WORKDIR /home/$USER_NAME

# git config + github known_hosts/ssh config. No private key is baked — the
# IdentityFile is generated per-container at runtime (base scripts/entry.sh) or
# mounted by the operator.
RUN git config --global user.name $USER_NAME \
    && git config --global user.email $USER_EMAIL \
    && mkdir -p /home/$USER_NAME/.ssh \
    && ssh-keyscan -H github.com > /home/$USER_NAME/.ssh/known_hosts \
    && printf 'Host github.com\n\tStrictHostKeyChecking no\n\tIdentityFile /home/%s/.ssh/id_rsa\n\tUpdateHostKeys yes\n' "$USER_NAME" >> /home/$USER_NAME/.ssh/config \
    && chmod 700 /home/$USER_NAME/.ssh \
    && chmod 644 /home/$USER_NAME/.ssh/config /home/$USER_NAME/.ssh/known_hosts

# ICU, installed explicitly: in base it is only a transitive dependency of gitg
# (via libgspell), so a base cleanup could drop it, and without it every managed
# `dotnet` command aborts ("Couldn't find a valid ICU package"). The soname tracks
# the Ubuntu release (26.04 = libicu78); bump it with UBUNTU_VERSION.
RUN sudo apt-get update \
    && sudo apt-get install -y --no-install-recommends libicu78 \
    && sudo apt-get clean && sudo rm -rf /var/lib/apt/lists/*

# DOTNET_ROOT as an image ENV, not only via the ENTRYPOINT's `mise env`: `docker
# exec`, `--entrypoint bash -c` and CI `container:` steps skip the entrypoint, and a
# built app's native launcher (bin/.../<app>) needs DOTNET_ROOT to find the runtime.
# mise's dotnet backend uses an existing DOTNET_ROOT as the install root.
ENV DOTNET_ROOT="${MISE_DATA_DIR}/dotnet-root"

# .NET SDKs (supported major lines, side by side in DOTNET_ROOT) via mise, as a
# GLOBAL conf.d fragment so they resolve from any working directory. The base
# config.toml wins on a conflict, so this file may only ADD tools.
COPY --chown=$USER_UID:$USER_GID .mise.toml /home/$USER_NAME/.config/mise/conf.d/dotnet.toml
# --jobs 1: mise's dotnet backend downloads ONE shared dotnet-install.sh; parallel
# SDK installs raced on it in CI (2-vCPU runner: 11.0.101 failed "Permission denied"
# 173 ms in while 10.0.405 used the same script fine). Not reproduced locally (32
# cores, nor pinned to one CPU), so the race is inferred from the CI log; serial
# installs are safe either way, and only the SDKs install in this layer.
RUN mise trust /home/$USER_NAME/.config/mise/conf.d/dotnet.toml && mise install --yes --jobs 1 && mise reshim

CMD ["/bin/bash"]
ENTRYPOINT bash -c "source $HOME/scripts/entry.sh && $0 $@"
