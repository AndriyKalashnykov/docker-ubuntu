# https://hub.docker.com/_/ubuntu/

# renovate: datasource=docker depName=ubuntu versioning=ubuntu
ARG UBUNTU_VERSION="26.04"
# Pinned digest of the ubuntu:${UBUNTU_VERSION} multi-arch manifest list — for
# reproducibility/supply-chain. Renovate keeps it current via the renovate.json
# customManager that captures the UBUNTU_VERSION tag + this digest together.
# Kept separate from UBUNTU_VERSION because that var doubles as the published
# image tag (docker-ubuntu-base:<ver>), which cannot carry an @sha256 suffix.
ARG UBUNTU_DIGEST="sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd"

# Pulled from mirror.gcr.io (Google's Docker Hub mirror), not docker.io: Docker Hub
# refused anonymous GitHub-runner pulls on 2026-12-16. Same image: the pinned digest
# is the docker.io manifest list (mirror.gcr.io/library/ubuntu:26.04 measured equal),
# and a digest the mirror does not hold fails the build (fail-closed). Renovate reads
# the two ARG lines above (custom regex managers), not this FROM line.
FROM mirror.gcr.io/library/ubuntu:${UBUNTU_VERSION}@${UBUNTU_DIGEST}

ARG USER_UID="1000"
ARG USER_GID="1000"
ARG USER_NAME="user"
ARG IMAGE_LABEL="docker-ubuntu-base"
# The image user, recorded as ENV so every variant built FROM base reads the SAME
# values (COPY --chown, USER, paths) instead of re-declaring its own defaults.
ENV DEV_USER=$USER_NAME DEV_UID=$USER_UID DEV_GID=$USER_GID

# mise (https://mise.jdx.dev) — the single tool-version manager for the whole
# image hierarchy. Pinned; Renovate tracks the GitHub release.
# renovate: datasource=github-releases depName=jdx/mise
ARG MISE_VERSION="v2026.12.11"

ENV DEBIAN_FRONTEND=noninteractive
ENV TERM=xterm
ENV TZ=America/New_York
RUN ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone

LABEL stage=$IMAGE_LABEL

# Run RUN steps under bash with pipefail so a failure anywhere in a pipe
# (curl … | sh, echo … | chpasswd) fails the build. Persists for all RUNs below.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Ubuntu 24.04+ ships a stock `ubuntu` user at UID/GID 1000 — remove it before
# creating ours so the requested UID/GID is free. `--no-log-init` avoids a huge
# sparse lastlog/faillog file (hadolint DL3046).
RUN (userdel -r ubuntu 2>/dev/null || true) \
    && (groupdel ubuntu 2>/dev/null || true) \
    && groupadd -g $USER_GID $USER_NAME \
    && useradd -m --no-log-init -g $USER_GID -u $USER_UID --shell /bin/bash $USER_NAME

# apt-retry: every RUN that runs apt-get update (here and in java/go/dotnet, which
# inherit this file) sources it and retries the step while an Ubuntu mirror is
# mid-publish ("Mirror sync in progress?", "Hash Sum mismatch", a .deb 404); any
# other failure stops at once. Sourced, not executed, so the loop is written out
# in each RUN and hadolint still sees apt-get. `make lint` (check-apt-retry)
# fails on an apt-get update or get.docker.com RUN without it.
# The dir is created first: COPY --chmod applies its mode to the parent dirs it
# creates too (measured: the dir became 0644, so the image user, which sources the
# helper in java/go/dotnet, could not enter it).
RUN install -d -m 0755 /usr/local/lib/docker-ubuntu
COPY --chmod=0644 build/apt-retry.sh /usr/local/lib/docker-ubuntu/apt-retry.sh

# Single apt layer: update once, install the curated toolset with
# --no-install-recommends (DL3015), then clean the apt lists in the same layer
# (DL3009). Verified the curated packages keep their real binaries under
# --no-install-recommends (e.g. postgresql-client Depends: postgresql-client-18,
# so psql is preserved; it is a Depends, not a Recommends).
RUN . /usr/local/lib/docker-ubuntu/apt-retry.sh \
    && until { apt-get update && apt-get install -y --no-install-recommends \
    apt-transport-https ca-certificates apt-utils software-properties-common curl wget lsb-release sudo locales xclip xsel bash-completion \
    vim nano zip unzip unrar openssl ssh openssh-client tree git gitg git-lfs graphviz \
    gnupg gnupg2 net-tools jq httpie htop nmon iputils-ping html-xml-utils libxml2-utils xmlstarlet libnss3-tools slirp4netns \
    xdotool buildah podman skopeo postgresql-client make gcc python3-dev python3-pip python3-crcmod; \
    } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done \
    && apt_retry_done \
    && apt-get autoremove -y \
    && apt-get autoclean \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/cache/apt \
    && rm -f /etc/ssh/ssh_host_* \
    && localedef -i en_US -c -f UTF-8 en_US.UTF-8

# Docker-in-Docker via the official convenience script.
# https://devopscube.com/run-docker-in-docker/
# The script runs apt-get update/install itself (stdout silenced, apt errors on
# stderr), so it is retried like the apt layer above; it leaves its apt lists
# behind (45 MB measured), removed here. --show-error: with -s alone a curl failure
# (measured: exit 6, DNS) leaves the log empty, and only curl's own error names it.
# --retry 3 --retry-all-errors: curl retries the script download itself (any
# failure, 1/2/4 s back-off) before the loop sees it; base's curl 8.18.0 has the flag.
# --max-time 120 bounds one hung transfer. Downloaded to a file (-o), then run: a
# curl retry into a PIPE splices the failed attempt's partial body in front of the
# full one (measured, curl 8.18.0: "echo FULL-BOecho FULL-BODY-LINE-1"), and sh
# would run that; with -o curl truncates the file before each retry (measured).
# A retry re-runs the whole script (read at get.docker.com commit 8ad27bd): it
# rewrites docker.list and the key and re-runs apt-get install, so a re-run is
# idempotent; it warns and sleeps 20 s only when `docker` already exists
# (do_install's command_exists check). The apt layer above installs no docker
# command (simulated: 410 packages, no docker* or podman-docker), and apt fetches
# every .deb before dpkg runs, so an attempt that failed on a fetch leaves none.
RUN . /usr/local/lib/docker-ubuntu/apt-retry.sh \
    && until { curl -fsSL --show-error --retry 3 --retry-all-errors --max-time 120 -o /tmp/get-docker.sh https://get.docker.com/ && sudo sh /tmp/get-docker.sh; } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done \
    && apt_retry_done \
    && rm -f /tmp/get-docker.sh \
    && sudo usermod -aG docker $USER_NAME \
    && rm -rf /var/lib/apt/lists/*

RUN usermod -aG sudo $USER_NAME && mkdir -p /home/$USER_NAME/.ssh/ && sed -i.bkp -e 's/%sudo\s\+ALL=(ALL\(:ALL\)\?)\s\+ALL/%sudo ALL=NOPASSWD:ALL/g' /etc/sudoers

COPY ./scripts/ /home/$USER_NAME/scripts
# Modes must not follow the builder's umask: entry.sh runs at every start for a user
# with passwordless sudo, so it must never be group/world-writable. gpg-rt is git's
# gpg.program (set at runtime), so it must stay executable whatever the checkout's modes.
RUN chmod -R go-w /home/$USER_NAME/scripts \
    && chmod 0755 /home/$USER_NAME/scripts/gpg-rt /home/$USER_NAME/scripts/entry.sh /home/$USER_NAME/scripts/setup-credentials.sh \
       /home/$USER_NAME/scripts/start-dockerd.sh

# NOTE: no SSH key, identity or other credential is baked into any image — a
# private key in a published image ships the same "private" key to everyone who
# pulls it (and Trivy flags it). scripts/setup-credentials.sh sets identity, keys,
# the PAT and GPG signing up at container start, on the container-private
# /run/docker-ubuntu tmpfs that `make run-*` mounts (never /dev/shm, which
# --ipc=host/container: shares); without that mount it applies the identity only.

# No passwords: build args land in `docker history`, so a password set here is
# published with the image. root is locked, and the user has passwordless sudo
# (sudoers above) and no usable login password.
RUN passwd -l root && passwd -l $USER_NAME

# PODMAN_NESTED=1 (make run-*) puts podman's storage on an anonymous volume at
# ~/.local/share/containers; a new volume copies the ownership of the image dir it
# covers, so the dir must exist here, owned by the user (without it the volume is
# root-owned and rootless podman fails; measured).
RUN mkdir -p /home/$USER_NAME/.local/share/containers \
    && chown -R $USER_UID:$USER_GID /home/$USER_NAME/

# Marker: this image supports the nested opt-ins (start-dockerd.sh via entry.sh,
# containers.conf, the storage dir above). make run-* refuses DOCKER_NESTED=1 /
# PODMAN_NESTED=1 on an image whose Env lacks it (built before them), instead of
# starting a container where they silently do nothing.
ENV DEV_NESTED_OPTINS=1

# Use the user NAME (not numeric uid:gid) so Docker loads the supplementary
# groups (sudo, docker) — required for passwordless sudo in downstream builds.
USER $USER_NAME
WORKDIR /home/$USER_NAME

# --- Tool management via mise -------------------------------------------------
# Tools are installed for the non-root user; the layer persists into the java/go/dotnet
# images (which ADD tools via ~/.config/mise/conf.d/<img>.toml; this config wins on a conflict).
ENV MISE_DATA_DIR="/home/$USER_NAME/.local/share/mise"
ENV PATH="/home/$USER_NAME/.local/bin:/home/$USER_NAME/.local/share/mise/shims:$PATH"
# curl retries the installer download itself (--retry-all-errors: a reset, a 5xx,
# a timeout; --max-time bounds one hung transfer); the installer's own GitHub
# download of the pinned mise release is its business (not retried here). To a
# file, then run, never `| sh`: a retry into a pipe splices the failed attempt's
# partial body in front of the full one (see the get.docker.com RUN above).
RUN curl -fsSL --show-error --retry 3 --retry-all-errors --max-time 60 -o /tmp/mise-install.sh https://mise.run \
    && MISE_VERSION=$MISE_VERSION sh /tmp/mise-install.sh \
    && rm -f /tmp/mise-install.sh
COPY --chown=$USER_UID:$USER_GID .mise.toml /home/$USER_NAME/.config/mise/config.toml
# downloads-cas holds mise's download archives (~456 MB measured); nothing installed
# links to them, so they go in this same RUN (a later RUN would not shrink the image).
# Not `mise cache clear`: that also drops version lists and task caches.
# SC2016: the single quotes are intentional — the literal string
# `eval "$(mise activate bash)"` must be written to .bashrc and evaluated per
# shell at runtime, NOT expanded at build time.
# hadolint ignore=SC2016
RUN mise trust /home/$USER_NAME/.config/mise/config.toml \
    && mise install --yes \
    && mise reshim \
    && rm -rf "/home/$USER_NAME/.cache/mise/downloads-cas"
# -----------------------------------------------------------------------------

# --- Shared profile (every image inherits it) ----------------------------------
# base/profile is the one shared profile: .bashrc (mise activation is INSIDE it,
# so it cannot be lost by an append going missing), aliases, git config, global
# excludes, SSH client config. Variant images ADD drop-ins through their own
# profile/ (.bashrc.d/*.sh, .gitconfig.d/image). --chown: the user must own
# ~/.bashrc.d and ~/.gitconfig.d, and git aborts on an unreadable include.
COPY --chown=$USER_UID:$USER_GID ./profile/ /home/$USER_NAME/
# GitHub host key, known at build time (no credentials involved).
# Scanned keys are compared with GitHub's published fingerprints (documented
# constants, https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints);
# a mismatch fails the build instead of baking an attacker's key into a published image.
# The scan is retried (3 attempts, 10 then 20 s apart, -T 10 per attempt) until it
# returns all three key types; the fingerprint check below still decides.
RUN for i in 1 2 3; do \
      if ssh-keyscan -T 10 -t ed25519,rsa,ecdsa github.com > /home/$USER_NAME/.ssh/known_hosts 2>/dev/null \
         && [ "$(grep -c . /home/$USER_NAME/.ssh/known_hosts)" -ge 3 ]; then break; fi; \
      if [ "$i" -eq 3 ]; then echo "ssh-keyscan github.com: no complete answer after 3 attempts" >&2; exit 1; fi; \
      echo "ssh-keyscan github.com: attempt $i/3 incomplete; retrying in $((i * 10))s" >&2; sleep $((i * 10)); \
    done \
    && test "$(ssh-keygen -lf /home/$USER_NAME/.ssh/known_hosts | awk '{print $2}' | sort | tr '\n' ' ')" \
         = "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s " \
    && chmod -R go-w /home/$USER_NAME \
    && chmod 700 /home/$USER_NAME/.ssh \
    && chmod 644 /home/$USER_NAME/.ssh/config /home/$USER_NAME/.ssh/known_hosts

CMD ["/bin/bash"]
# Exec form, declared once here and inherited by every variant: arguments keep
# their quoting (`docker run IMG bash -c 'echo a b'` works) and the user's
# command replaces the wrapper shell as PID 1. entry.sh is sourced by ABSOLUTE path
# and only for the image user: under `-u 0` or an arbitrary uid there is no such
# file in $HOME, and the command must still run (exec never depends on the source).
ENTRYPOINT ["/bin/bash", "-c", "if [ \"$(id -u)\" = \"$DEV_UID\" ] && [ -r \"/home/$DEV_USER/scripts/entry.sh\" ]; then source \"/home/$DEV_USER/scripts/entry.sh\"; fi; exec \"$@\"", "--"]
