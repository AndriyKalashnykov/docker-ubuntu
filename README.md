[![CI](https://github.com/AndriyKalashnykov/docker-ubuntu/actions/workflows/main.yml/badge.svg)](https://github.com/AndriyKalashnykov/docker-ubuntu/actions/workflows/main.yml)
[![Hits](https://hits.sh/github.com/AndriyKalashnykov/docker-ubuntu.svg?view=today-total&style=plastic)](https://hits.sh/github.com/AndriyKalashnykov/docker-ubuntu/)
[![License: MIT](https://img.shields.io/badge/License-MIT-brightgreen.svg)](https://opensource.org/licenses/MIT)
[![Renovate enabled](https://img.shields.io/badge/renovate-enabled-brightgreen.svg)](https://app.renovatebot.com/dashboard#github/AndriyKalashnykov/docker-ubuntu)

# Ubuntu Dev-Container Images — Reproducible DevOps Toolchain

A layered set of Ubuntu-based development-environment Docker images. A common
**base** image ships a broad cloud-native / DevOps toolchain (kubectl, helm,
kustomize, k9s, kind, flux, conftest, opa, Docker, podman, …); the **java**,
**go** and **dotnet** variants build on it with their respective language stacks
(dotnet ships every Microsoft-supported .NET SDK line side by side). Every
mise-managed tool is pinned and Renovate-tracked (the Docker engine and apt packages
are not) — see [TOOLING.md](./TOOLING.md).

Images are hadolint-linted, smoke-tested offline (every pinned tool runs at its
pinned version; a missing, wrong-version or unmapped tool fails the check),
Trivy-scanned (filesystem + image OS packages, plus an all-severity secret scan of
the whole repo and of every image; language packages inside images, e.g. the .NET
SDK's own NuGet deps, are not gated), cosign keyless-signed (each published image
holds an SPDX SBOM in its image index), and published to GHCR through a
Renovate-managed GitHub Actions pipeline.

**Contents:** [Image hierarchy](#image-hierarchy) ·
[Tooling & versions](#tooling--versions) · [Prerequisites](#prerequisites) ·
[Quick start](#quick-start) ·
[Containers inside a dev container (Docker and podman)](#containers-inside-a-dev-container-docker-and-podman) ·
[Identity and credentials](#identity-and-credentials) ·
[Shell profile](#shell-profile-and-per-language-settings) ·
[Build an app inside the container](#build-a-java-go-or-net-app-inside-the-container) ·
[Select a .NET SDK](#select-a-net-sdk) · [Make targets](#make-targets) ·
[Environment variables](#environment-variables) · [CI/CD](#cicd) · [License](#license)

## Image hierarchy

```text
ubuntu:26.04 (LTS)
  └─ docker-ubuntu-base   base + DevOps toolchain (mise-managed) + Docker and podman CLIs,
       │                   git, gpg, shared shell profile, runtime identity setup
       ├─ docker-ubuntu-java   + Java 25 LTS / Maven / Gradle
       ├─ docker-ubuntu-go     + Go toolchain & dev CLIs, kubebuilder, goreleaser,
       │                         PostgreSQL server
       └─ docker-ubuntu-dotnet + .NET SDKs: every supported major line side by side
                                 (11 STS = default, 10 LTS), ICU
```

The `java`, `go` and `dotnet` images are built `FROM <registry>/<owner>/docker-ubuntu-base`,
with the owner derived from your `origin` remote (a fork builds on its own base), so
`make build-java` / `make build-go` / `make build-dotnet` depend on `make build-base`.

## Tooling & versions

All CLI tools are managed by **[mise](https://mise.jdx.dev)** and pinned in
per-image `.mise.toml` files (`base/.mise.toml`, `java/.mise.toml`,
`go/.mise.toml`, `dotnet/.mise.toml`); the base OS (tag + digest) and mise itself are pinned via
Dockerfile `ARG`s, the host-side lint images (hadolint, actionlint, renovate) as
tag@digest in the Makefile, the CI Trivy CLI as `TRIVY_CLI_VERSION` in
`main.yml`, and the CI SBOM generator as `SBOM_GENERATOR` (tag@digest) in
`build-images.yml`. Everything is kept current automatically by Renovate.
The full strategy and the list of what is/ isn't mise-managed is documented in
**[TOOLING.md](./TOOLING.md)**.

## Prerequisites

| Requirement | Notes |
|-------------|-------|
| [Docker](https://docs.docker.com/get-docker/) with BuildKit | the Makefile sets `DOCKER_BUILDKIT=1` |
| GNU Make 4.3+, bash 4+, Linux host | a `.env` needs make ≥ 4.2 (the Makefile refuses older) and bash ≥ 4 (`scripts/env-load.sh`; macOS `/bin/bash` 3.2 is refused); the `run-*` targets use `$XDG_RUNTIME_DIR` (else `/dev/shm`) and GNU `stat`; on macOS use the `docker run` examples below (the images are amd64-only, so Apple Silicon runs them under emulation) |
| [Git](https://git-scm.com/) | derives the image namespace and the default identity; `lint` lists tracked files |
| a clone with a GitHub `origin` remote | `build-*` / `run-*` derive the image namespace from it; otherwise pass `REGISTRY_OWNER=<owner>` |
| Python 3.11+ (`tomllib`) | reads the mise manifests: `smoke-*`, `lint`/`ci` (the `check-dotnet-support` fixture tests) and `check-dotnet-support` |
| `curl` + network | only for `make check-dotnet-support` (fetches Microsoft's `releases-index.json`) |
| `gh`, logged in (optional) | your GitHub login inside `run-*`; with `TRUST_CONTAINER=1` also the `gh` token |
| `gpg` with `user.signingkey` set (optional) | commit signing through your forwarded gpg-agent |
| rootless podman with `podman.socket` (optional) | only for `PODMAN_SOCKET=1` (`systemctl --user enable --now podman.socket`) |
| `GITHUB_PAT` (write:packages), `trivy` | only for `make login` / a local `push-*` to GHCR (CI publishes) |

**All four images build with no host secrets and carry no identity**: the git
identity in every image is the placeholder `user <user@test.com>`, every account is
password-locked, and `scripts/check-public-image.sh` (run by every smoke and before
every push) fails an image that carries an email, a token, a credential file or an
unlocked account. Your identity and credentials are applied **at container start**
(see [Identity and credentials](#identity-and-credentials)).

## Quick start

```bash
make run-java                   # pulls the image if it is not local (base, java, dotnet are published); your git identity applied
                                # a local image is never re-pulled: `docker pull ghcr.io/<owner>/docker-ubuntu-java:26.04` updates it
make run-java TRUST_CONTAINER=1 # + your ssh-agent, gpg-agent signing, ~/.ssh keys and gh token
make build-go && make run-go    # go is not published: build it first
make build-dotnet               # build any image locally from this checkout
make run-java DOCKER_SOCKET=1   # + docker inside, using your host's Docker: root on the host (see "Containers inside")
```

`run-*` drops you into an interactive `bash` shell with the full toolchain on
`PATH` (`JAVA_HOME` / `GOROOT` set by the entrypoint; `DOTNET_ROOT` is an image
`ENV`, so it is also set under `docker exec`). Every `run-*` mounts a private
tmpfs at `/run/docker-ubuntu` for its runtime credentials; `run-base` / `run-java` /
`run-dotnet` mount nothing else, so to work on a project, use the
[`docker run -v` examples](#build-a-java-go-or-net-app-inside-the-container).
`run-go` additionally bind-mounts this repository's checkout at `~/host_launchdir`
and names the container `docker-ubuntu-go` (`--name`), so one runs at a time. No
`run-*` mounts the host Docker socket unless you ask for it: running containers
from inside a dev container is an opt-in, see
[Containers inside a dev container](#containers-inside-a-dev-container-docker-and-podman).

## Containers inside a dev container (Docker and podman)

Every image (base, java, go, dotnet) has the `docker` CLI and `dockerd`, plus
`podman`, `buildah` and `skopeo` **installed**. In a plain `make run-*` none of them
can run a container: there is no Docker daemon to talk to, and podman fails with
`cannot clone: Operation not permitted` because the default container profile
forbids what it needs. Four opt-ins make them usable. Each works with every
`run-*` target, is on only for exactly `1` (empty or `0` is off; any other value is
refused), and is set on the command line or exported in your shell (a `.env` value
is refused, as for `TRUST_CONTAINER`).

**Read this first: three of the four make the container root on your host, and the
fourth makes it you.** Use them only for containers you would trust with that.

| Opt-in | What you get inside | What it grants or costs | Host needs | Example |
|--------|---------------------|-------------------------|------------|---------|
| `DOCKER_SOCKET=1` | `docker` uses your **host's** Docker daemon (Docker-out-of-Docker): containers you start are siblings on the host | **root on the host**: anyone with the Docker socket can mount `/` | a rootful Docker engine; the socket of your current `docker context` (`unix://` only), or `DOCKER_SOCKET_PATH` | `make run-go DOCKER_SOCKET=1` |
| `PODMAN_SOCKET=1` | `podman` (as `podman --remote`, via `CONTAINER_HOST`) uses your host's **rootless** podman | **your host account**: it can mount your home directory (keys, tokens, shell profile), and so **root on the host** the next time you use `sudo` or `docker` (it can rewrite your `~/.bashrc` or `~/.ssh`) | `systemctl --user enable --now podman.socket`; the socket at `$XDG_RUNTIME_DIR/podman/podman.sock`, or `PODMAN_SOCKET_PATH` | `make run-java PODMAN_SOCKET=1` |
| `DOCKER_NESTED=1` | a **separate** `dockerd` runs inside the container (Docker-in-Docker); its images and containers live in an anonymous volume that `--rm` deletes on exit | **root on the host**: `--privileged` (every host device and capability, no seccomp or AppArmor) plus the image's passwordless `sudo` | nothing beyond Docker | `make run-base DOCKER_NESTED=1` |
| `PODMAN_NESTED=1` | rootless `podman` runs its own containers inside (storage in an anonymous volume, network through slirp4netns) | **root on the host**: `CAP_SYS_ADMIN` with no seccomp, AppArmor or `/proc` masking lets `sudo` write host-global `/proc/sys` settings such as `kernel.core_pattern` (a command the host kernel runs as root; measured writable) | nothing beyond Docker | `make run-dotnet PODMAN_NESTED=1` |

**Combinations.** Two pairs are refused: `DOCKER_SOCKET=1` with
`DOCKER_NESTED=1` (both own `/var/run/docker.sock` inside), and `PODMAN_SOCKET=1`
with `PODMAN_NESTED=1` (`CONTAINER_HOST` sends every podman call to the host, so
nothing would run nested). Any other combination works: for example
`make run-java DOCKER_SOCKET=1 PODMAN_SOCKET=1` gives both host engines,
`make run-base DOCKER_NESTED=1 PODMAN_NESTED=1` runs both inside (`--privileged`
already covers what podman needs), and `make run-go DOCKER_NESTED=1 PODMAN_SOCKET=1`
pairs an inner dockerd with your host's podman.

**The warnings.** Each active opt-in prints one line on stderr when the container
starts, so the grant is never silent; each line ends with what it grants:

| Line starts with | Ends with |
|------------------|-----------|
| `run: DOCKER_SOCKET=1: the host Docker socket is mounted` | `any process in this container is root on the host` |
| `run: PODMAN_SOCKET=1: the host podman socket is forwarded` | `it acts as your host account (it can mount your home), and so as root on the host the next time you use sudo or docker` |
| `run: DOCKER_NESTED=1: --privileged` | `any process in this container is root on the host` |
| `run: PODMAN_NESTED=1: CAP_SYS_ADMIN with no seccomp` | `any process in this container is root on the host` |
| `docker-nested: dockerd is running inside this container` | (`DOCKER_NESTED=1`) the inner daemon is up; its log is `/var/log/dockerd-nested.log` |
| `docker-nested: not waiting (DOCKERD_WAIT_SECONDS=0)` | (`DOCKER_NESTED=1`) dockerd is still starting; `docker` may find no socket for a few seconds |

**An opt-in voids what `TRUST_CONTAINER` off protects.** Leaving
`TRUST_CONTAINER` off keeps your agents, `~/.ssh` keys and `gh` token out of the
container, but a container that is root on the host, or acts as your host account,
can read them from the host anyway. So with any opt-in on, the start-up notice says
so: `... are NOT forwarded (...), but DOCKER_SOCKET=1 can read them from the host`
(naming every active opt-in). With `TRUST_CONTAINER=1` as well nothing changes:
the container could already reach them.

**Troubleshooting.**

- `no socket there` for `DOCKER_SOCKET_PATH`: the Docker daemon is not running
  (start it: `sudo systemctl enable --now docker`), or your current context points
  elsewhere. Check `docker context ls`; a `tcp://`
  or `ssh://` context is refused (only a local socket can be mounted), so set
  `DOCKER_SOCKET_PATH=/path/to/docker.sock`.
- `no socket there` for `PODMAN_SOCKET_PATH`, or `XDG_RUNTIME_DIR is empty`:
  start the user socket with `systemctl --user enable --now podman.socket` (in a
  login session, where `XDG_RUNTIME_DIR` is set), or pass `PODMAN_SOCKET_PATH`.
- `rootless or userns-remapped Docker engine is not supported yet`: with a rootless
  (or `userns-remap`) Docker engine, a forwarded socket is owned by an unmapped
  root inside the container. Not supported; `DOCKER_NESTED=1` and `PODMAN_NESTED=1`
  on a rootless engine are untested.
- A path with `:` or `,` is refused (it would break `docker run -v`), as is one
  with whitespace or `* ? [`.
- Restarted the host daemon or `podman.socket`? Restart the container: the old
  bind mount still points at the removed socket.
- `docker info failed: the Docker daemon is not running, or docker is
  podman-docker`: all four opt-ins require a Docker engine as the outer engine; a
  host whose `docker` is the podman-docker shim is not supported. The socket
  opt-ins check it (`docker info`, plus `docker context` for `DOCKER_SOCKET`); the
  nested ones are untested there.
- `has no DEV_NESTED_OPTINS=1 (built before the nested opt-ins)`: the image
  predates `DOCKER_NESTED`/`PODMAN_NESTED` (it has no dockerd start-up and no
  podman storage set-up), so they would silently do nothing. The error prints
  both fixes: rebuild it (`make build-java`, …) or update it
  (`docker pull -- ghcr.io/<owner>/docker-ubuntu-java:26.04`). If `run-*` has just
  pulled it, the published image lacks the marker: build it locally.
- `DOCKER_NESTED=1` but `docker info` fails inside: the start-up line says
  `dockerd exited before it was ready` or `did not come up within Ns`, followed by
  the tail of `/var/log/dockerd-nested.log`; it needs the `--privileged` the opt-in
  adds. `DOCKERD_WAIT_SECONDS` (shell or command line, `0`-`9999`, default 20)
  bounds the wait: `make run-base DOCKER_NESTED=1 DOCKERD_WAIT_SECONDS=60` (`0`
  does not wait: dockerd keeps starting in the background, so the first `docker`
  command may find no socket yet). Set without `DOCKER_NESTED=1` it is ignored, with
  one warning line. Under
  `--network none` sudo also prints `unable to resolve host`; it is harmless.
- Docker Desktop for Linux: `DOCKER_SOCKET=1` is not supported there (untested).
  Its context socket (`~/.docker/desktop/docker.sock`) is on your host while the
  daemon runs in Desktop's VM, and the path the recipe checks and mounts is the
  host's, not the VM's socket.
- `PODMAN_SOCKET=1` and a podman version mismatch (untested): the container's
  podman is Ubuntu 26.04's, used as a remote client of your host's podman service.
  A client and service of different major versions may refuse each other or fail
  on some commands; compare `podman --version` inside with `podman version` on the
  host.

The smoke test runs `DOCKER_NESTED` (the nested dockerd builds a `FROM scratch`
image from the image's static `yq` and runs it) and `PODMAN_NESTED` (it runs the
same binary with `podman run --rootfs`; overlay storage, slirp4netns, `podman
unshare`) offline in every image; the make side (flags, refusals, warnings) is
covered by `make lint`.

## Identity and credentials

Every `make run-*` target (base, java, go, dotnet, and any image added later)
applies the same runtime setup, from `base/scripts/setup-credentials.sh`. The
defaults come from your host, so on a machine where `git config --global`, `gh` and
(for signing) `user.signingkey` are set up there is nothing to set:

| What | Default | With `TRUST_CONTAINER=1` |
|------|---------|--------------------------|
| git name / email | your `git config --global user.name` / `user.email` | same |
| GitHub login (`GITHUB_USER`) | the account `gh` is logged into | same |
| SSH | a throwaway per-container key (only with `make run-*` or the `--tmpfs` below; a new one at every start) | your ssh-agent, forwarded; your `~/.ssh/id_{ed25519,ecdsa,rsa}` keys, read-only |
| git over HTTPS to github.com | `GITHUB_PAT`, if exported and `GITHUB_USER` is known | `GITHUB_PAT`, else your `gh` login token |
| commit signing | off; `SIGN_COMMITS=1` signs with the throwaway SSH key (see below) | through your gpg-agent, enabled only if a test signature succeeds at start |
| `GOPRIVATE` (go) | `github.com/<GITHUB_USER>` | same |
| passwords | accounts locked (passwordless `sudo` works) | same |

With your own SSH key (a forwarded ssh-agent holding keys, or a mounted `~/.ssh`
key) and no PAT credential, git rewrites `https://github.com/` to SSH
(`url.git@github.com:.insteadOf`), so HTTPS clone URLs use your key.

```bash
make run-go                                    # your identity only
make run-go TRUST_CONTAINER=1                  # + your agents, ~/.ssh keys and gh token
export TRUST_CONTAINER=1   # put it in your shell profile; .env refuses it
GIT_USER_EMAIL=me@work.example make run-java   # override one value for one run
GPG_SIGNING_KEY= make run-go TRUST_CONTAINER=1 # forward ssh, but no commit signing
make run-go SIGN_COMMITS=1                     # nothing forwarded; sign with a throwaway key
```

**What `TRUST_CONTAINER=1` exposes.** Your private keys stay on the host, but any
process in the container can *use* them while it runs: ssh to any host with any key
in your agent (and remove keys from it), sign, and **decrypt** anything encrypted to
a GPG key whose passphrase is cached. The `gh` token can write to all your
repositories. Turn it on for containers you trust. Without it, `run-*` prints a
notice that nothing was forwarded; with it, only the signing result is reported.
Leaving it off protects you only while no container opt-in is on:
`DOCKER_SOCKET=1`, `DOCKER_NESTED=1` and `PODMAN_NESTED=1` make the container root
on the host, and `PODMAN_SOCKET=1` makes it your host account (and so root the next
time you use `sudo` or `docker`), so any of them can
read your agents, keys and token from the host whatever this setting (the notice
then names the opt-in; see
[Containers inside](#containers-inside-a-dev-container-docker-and-podman)).

Forwarded sockets, mounted key files (`~/.ssh/id_*`, `GPG_SECRET_KEY_FILE`, mode
0600) and files written to bind mounts work only when your host uid is the image
user's uid (1000 in the published images). On another uid, build locally:
`make build-java USER_UID=$(id -u) USER_GID=$(id -g)`.

**Signing.** With your gpg-agent forwarded, signing happens on the host (a
passphrase prompt, if any, appears in your desktop session). It is switched on only
if a test signature succeeds at container start, so a missing pinentry or an
uncached passphrase leaves commits unsigned instead of failing them. On a host
without a gpg-agent, export a key file instead (this is its own opt-in):

```bash
rm -f ~/gpg-secret.key   # umask protects only a NEW file; delete it again when you stop using the fallback
(umask 077; gpg --export-secret-keys --armor KEYID > ~/gpg-secret.key)
read -rs GPG_PASSPHRASE && export GPG_PASSPHRASE GPG_SECRET_KEY_FILE=~/gpg-secret.key
make run-go
```

**Signing without forwarding anything (`SIGN_COMMITS=1`).** Commits are signed with
the container's throwaway SSH key (git's SSH signing: no gpg-agent, nothing
expires). Every container start makes a new key, so a `docker restart` or a second
run of the setup means a new key to register. Shells opened with `docker exec`
(IDEs, scripts) sign too. At start it prints the key's
fingerprint and public key. GitHub shows those commits as **Verified** only if you
add that key under Settings > SSH and GPG keys as a **Signing Key**, which grants
no repository access; never add it as an authentication key. Otherwise GitHub
shows them as Unverified. It applies only when no gpg-agent is forwarded, no GPG key
file is mounted and SSH uses the throwaway key (no forwarded ssh-agent holding keys,
no mounted `~/.ssh` key); otherwise your own setup wins (a GPG one silently, an SSH
one or a forwarded gpg-agent with a notice). It needs a real git identity, which
`make run-*` takes from your host `git config --global`. `make run-*` removes the
container on exit, so each run creates a new key to register.

**Passwords.** The images set no password. To set one for a run, export it (shell
only, never `.env`); it is applied with `chpasswd` on stdin:

```bash
read -rs USER_PWD && read -rs ROOT_PWD && export USER_PWD ROOT_PWD
make run-base
```

The hash lands in the container's `/etc/shadow`, so a `docker commit` of that
container captures it (`check-public-image.sh` refuses such an image).

**Where it all goes.** Secrets and keys reach the container only as read-only file
mounts (`/run/secrets/`, `/run/host-ssh/`, `/run/host-gpg/`), never `-e` or argv; the
copies `setup-credentials.sh` makes, the GPG home and the runtime git config live on
a private tmpfs at `/run/docker-ubuntu`, which `make run-*` mounts
(`--tmpfs /run/docker-ubuntu:uid=<uid>,gid=<gid>,mode=0700,size=16m`, with the
image user's uid/gid) and `docker commit` does not capture. It is private to this
container unless you share it: a shared tmpfs volume, `--pid=container:` (same uid)
and `--volumes-from` (which also carries `/run/secrets/*`) all expose it; each needs
docker access, which is root on the host anyway. Commit signing set up there also
works from `docker exec` shells. The tmpfs owner was measured to map to the image
user under a rootless Docker daemon and under `userns-remap` too (full setup, signing
included). Host caveat, not specific to these images: where
`kernel.apparmor_restrict_unprivileged_userns=1`, the stock `docker:dind-rootless`
daemon image needs `rootlesskit` at `/usr/bin` (the path Ubuntu's AppArmor profile
covers). Identity
settings can come from the command line, the shell env (an empty export switches
one off) or a gitignored `.env` (see [`.env.example`](.env.example)); secrets come
from the shell env only: make refuses one in `.env` (the whole file is rejected) or
on the make command line (visible in `ps`).

Without that tmpfs (a bare `docker run`, Docker's default `--tmpfs` owned by root
with mode 1777, or one for another uid), `setup-credentials.sh` applies only your git
name and email: no SSH key, PAT, GPG, passwords or signing. When you offered
something it had to drop (a secret, a key, an agent, signing), it prints the exact
`--tmpfs` flag to add; a plain `docker run IMG cmd` prints nothing. Nothing is written to `/dev/shm`, so `--ipc=host` or a shared
IPC namespace changes nothing. If `make run-*` is
killed hard (SIGKILL, OOM, power loss), its temporary secret dir
(`docker-ubuntu.*`, mode 0700, in `$XDG_RUNTIME_DIR` or `/dev/shm`) stays until you
delete it or reboot.

> **Never** pass a secret as `docker build --build-arg` or a value on a command
> line: it lands in the image history and in `ps`.

## Shell profile and per-language settings

`base/profile/` is the shared profile (`.bashrc`, aliases, `.gitconfig`, global
excludes, ssh config) every image inherits. A variant adds or overrides through
its own `profile/`: `~/.bashrc.d/*.sh` (sourced last by `.bashrc`) and, optionally,
`~/.gitconfig.d/image` (included by `.gitconfig`; no image uses it yet). Settings
live where they take effect: image `ENV` for anything a non-interactive
`docker run IMG cmd` needs, tool config files for tool defaults, `.bashrc` for
interactive conveniences.

| Image | Settings |
|-------|----------|
| go | `GOTOOLCHAIN=local` (the pinned Go; a `go.mod` that needs a newer one fails clearly, `GOTOOLCHAIN=auto` per run overrides), `GOBIN=~/go/bin` on `PATH` |
| java | `~/.gradle/gradle.properties`: build cache and parallel builds on |
| dotnet | `~/.dotnet/tools` on `PATH` (`dotnet tool install -g`), `dotnet` tab completion |

## Build a Java, Go or .NET app inside the container

Mount your project and run the toolchain. The entrypoint activates mise, so
`java`/`mvn`/`gradle`/`go`/`dotnet` and `JAVA_HOME`/`GOROOT`/`DOTNET_ROOT` are ready
(the tools resolve from any working directory, not only under `$HOME`). A bare
`docker run` gets the placeholder identity (or `-e GIT_USER_NAME`/`-e GIT_USER_EMAIL`)
and no SSH key, PAT or signing; use `make run-*`, which also mounts the private
`/run/docker-ubuntu` tmpfs, for your full setup.

```bash
# Java (the pinned JDK, Maven and Gradle: see java/.mise.toml)
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 mvn -B package
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 gradle build

# Go (the pinned Go toolchain + dlv, goreleaser, swag, goose, …): build go locally first
make build-go
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 go build ./...
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 go test ./...

# .NET (the supported SDK lines; a bare `dotnet` uses the newest)
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 dotnet build
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 dotnet test

# …or open an interactive shell with your project mounted and work normally:
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 bash
```

The image user is `user` (uid 1000), so files are written as uid 1000. On another
uid, build the images with yours (`make build-java USER_UID=$(id -u) USER_GID=$(id -g)`):
`--user` with another uid still runs the command, but the toolchain under
`/home/user` is not reachable (`mvn: not found`). Each `--rm` run starts with empty
Maven, Go and NuGet caches; keep them in named volumes, which start out owned by the
image user: `-v m2:/home/user/.m2`, `-v gomod:/home/user/go/pkg/mod`,
`-v nuget:/home/user/.nuget/packages`. A fork's
go image is tagged `ghcr.io/<your-owner>/docker-ubuntu-go:26.04`.

> The **go** image is built and smoke-tested in CI but never published; build it
> locally with `make build-go` before running it (it is local-only by policy).

## Select a .NET SDK

The dotnet image ships exactly the .NET SDK major lines Microsoft currently
supports (today 11 STS and 10 LTS; .NET 9 reached end of life on 2026-11-10 and is
not shipped) and drops a line once it is EOL. Patch bumps within a line are
automatic (Renovate); adding a new GA line or dropping an EOL one is a manual edit
of `dotnet/.mise.toml`, flagged by `make check-dotnet-support` (needs `curl`,
network and Python 3.11+).

With no `global.json`, `dotnet` runs the newest shipped SDK (the 11 line). To only
*target* .NET 10, keep the default SDK and set `<TargetFramework>net10.0</TargetFramework>`.
To build with the 10 LTS SDK, add a `global.json`:

```bash
dotnet --list-sdks
dotnet new globaljson --sdk-version 10.0.100 --roll-forward latestFeature
dotnet --version   # expect the shipped 10.0.x SDK
```

`latestFeature` picks the highest shipped 10.0.x SDK, so the file survives patch and
feature-band bumps (an exact pin to the shipped patch from `dotnet --list-sdks` also
works, until Renovate bumps that line). The image ships one SDK per line: a `global.json` pinning an older feature
band with roll-forward disabled (e.g. `"version": "10.0.100", "rollForward": "disable"`)
fails with `A compatible .NET SDK was not found`.

## Make targets

Run `make help` for the authoritative list.

| Target | Description |
|--------|-------------|
| `help` | List available tasks on this project |
| `check-env` | Check that docker is installed and that .env/.env.example are valid .env data and set no secret |
| `check-host-paths` | Fail when a host path run-* mounts has whitespace or a glob character |
| `check-registry` | Fail unless the registry owner (derived from the origin remote) is usable |
| `login` | Log in to GHCR (needs GITHUB_PAT with write:packages, exported in the shell) |
| `lint` | Lint Dockerfiles (hadolint) + script +x check + check-dotnet-support fixtures + image wiring (+ its fixture tests) + smoke dr wrapper (offline) |
| `check-env-test` | RED-prove the .env loader and make's own guards (secrets, switches, selectors, -e, precedence, help) |
| `actionlint` | Lint GitHub Actions workflows (actionlint + bundled shellcheck) |
| `lint-scripts-exec` | Fail if any committed shell script lacks the +x bit |
| `ci` | Run local CI checks (lints + renovate config + build and smoke base/java/go/dotnet; not the online check-dotnet-support) |
| `renovate-validate` | Validate renovate.json against the Renovate schema (pinned image) |
| `smoke-image` | Smoke-test an already-built image (IMG=... MANIFESTS=...) |
| `smoke-base` | Run every base mise tool inside the built base image and check its pinned version |
| `smoke-java` | Same check for the java image (base + java tools) |
| `smoke-go` | Same check for the go image (base + go tools) |
| `smoke-dotnet` | Same check for the dotnet image (base + every pinned .NET SDK + default = newest) |
| `check-dotnet-support` | Fail when the pinned .NET lines differ from Microsoft's supported set (MODE=--pr: new GA line only warns) |
| `check-image-wiring` | Fail if an image dir (*/.mise.toml) lacks its smoke-DIR target (in ci), CI smoke step, images paths-filter entry, or a needed check=skip=InvalidDefaultArgInFrom in its Dockerfile's leading directive block (part of lint) |
| `check-image-wiring-test` | Offline fixture tests for check-image-wiring's directive arm (BuildKit directive grammar, required-ness, file states, end to end; part of lint) |
| `check-smoke-dr` | Fail if scripts/smoke-image.sh starts a container without its labelled dr wrapper (part of lint) |
| `check-dotnet-support-test` | Offline fixture tests for check-dotnet-support (every pass/fail arm; part of lint) |
| `smoke-red` | RED-prove the smoke check on throwaway broken images (needs base + java + dotnet built) |
| `build-base-inline-cache` | Build remote cache for the base image |
| `build-base` | Build base image |
| `run-base` | Run base image (opt-ins: DOCKER_SOCKET=1 PODMAN_SOCKET=1 DOCKER_NESTED=1 PODMAN_NESTED=1; [README "Containers inside"](#containers-inside-a-dev-container-docker-and-podman)) |
| `push-base` | Push base image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image) |
| `delete-base` | Delete base image locally |
| `build-java-inline-cache` | Build remote cache for the java dev image |
| `build-java` | Build java dev image |
| `run-java` | Run java dev image ([container opt-ins](#containers-inside-a-dev-container-docker-and-podman) as run-base) |
| `push-java` | Push java dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image) |
| `delete-java` | Delete java dev image locally |
| `build-dotnet-inline-cache` | Build remote cache for the dotnet dev image |
| `build-dotnet` | Build dotnet dev image (supported .NET SDK lines, default = newest) |
| `run-dotnet` | Run dotnet dev image ([container opt-ins](#containers-inside-a-dev-container-docker-and-podman) as run-base) |
| `push-dotnet` | Push dotnet dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image) |
| `delete-dotnet` | Delete dotnet dev image locally |
| `build-go` | Build go dev image (no secrets — image is credential-free) |
| `run-go` | Run go dev image (+ cwd at ~/host_launchdir; [container opt-ins](#containers-inside-a-dev-container-docker-and-podman) as run-base; no Docker socket unless DOCKER_SOCKET=1) |
| `push-go` | Push go dev image (BLOCKED by default — local-only by policy; set ALLOW_GO_PUSH=1) |
| `delete-go` | Delete go dev image locally |
| `build-all` | Build base + go + java + dotnet images |
| `check-go-push` | Refuse pushing the go image unless ALLOW_GO_PUSH=1 (go is local-only by policy) |
| `check-local-push` | Refuse a local publish unless ALLOW_LOCAL_PUSH=1 (CI is the publishing path) |
| `build-push-all` | Build and push the publishable images (base + java + dotnet; go is local-only) |
| `cleanup` | Cleanup docker images, containers, volumes, networks, build cache |

> **`make cleanup` is HOST-WIDE.** After this repo's images it runs `docker rmi -f`
> on every `<none>` image, removes every exited container, every bridge-driver
> network except the default `bridge` (a network still in use makes it fail), every
> dangling volume, then runs `docker builder prune -af`, whoever created them. Use
> `make delete-base` / `delete-java` / `delete-go` / `delete-dotnet` to remove only
> this repo's images.

## Environment variables

All optional. Precedence for the runtime variables (`USER_*`, `GIT_USER_*`,
`GITHUB_USER`, `GPG_*`, `TRUST_CONTAINER`, `SIGN_COMMITS`, `GOPRIVATE`, the container opt-ins): make command line > shell
env (an empty export switches a value off) > `.env` > default. `.env` is data, not
make code: `scripts/env-load.sh` validates it line by line, and make refuses the
whole file on any bad line or disallowed key. `make -e` is refused. Exceptions are
marked in the table; [`.env.example`](.env.example) documents the runtime ones.

| Variable | Purpose |
|----------|---------|
| `GIT_USER_NAME`, `GIT_USER_EMAIL` | git identity in `run-*` (default: host `git config --global`) |
| `GITHUB_USER` | GitHub login for the HTTPS credential and `make login` (default: host `gh` login) |
| `GPG_SIGNING_KEY` | signing key for the forwarded gpg-agent (default: host `user.signingkey`) |
| `TRUST_CONTAINER` | **command line or shell only** (refused in `.env`). `1` forwards your ssh-agent, gpg-agent, `~/.ssh` keys and `gh` token into `run-*` |
| `DOCKER_SOCKET`, `PODMAN_SOCKET`, `DOCKER_NESTED`, `PODMAN_NESTED` | **command line or shell only** (refused in `.env`). `1` lets containers run inside `run-*`: see [Containers inside a dev container](#containers-inside-a-dev-container-docker-and-podman) |
| `DOCKER_SOCKET_PATH`, `PODMAN_SOCKET_PATH` | **command line or shell only** (refused in `.env`). the host socket to forward (default: the current `docker context`'s `unix://` socket; `$XDG_RUNTIME_DIR/podman/podman.sock`) |
| `DOCKERD_WAIT_SECONDS` | **command line or shell only** (refused in `.env`). With `DOCKER_NESTED=1`: how long the container waits for its dockerd, `0`-`9999` seconds (default 20; `0` does not wait); any other value is refused. Without `DOCKER_NESTED=1` it is ignored with a warning |
| `SIGN_COMMITS` | `1` signs commits with the container's throwaway SSH key when no agent is forwarded and no key or key file is mounted |
| `GPG_SECRET_KEY_FILE`, `GPG_OWNERTRUST_FILE` | **command line or shell only** (refused in `.env`). GPG key file fallback for hosts without a gpg-agent |
| `GOPRIVATE` | `run-go` only: your private module paths/hosts, comma-separated (default: `github.com/<GITHUB_USER>`); runtime only, never baked into an image |
| `USER_UID`, `USER_GID`, `USER_NAME` | the image user, built into base (default `1000`/`1000`/`user`; must match the image you run, the published ones are `1000`/`1000`/`user`) |
| `GITHUB_PAT` | **shell only** (refused in `.env` and on the make command line). `make login` (needs write:packages); git's HTTPS credential in `run-*` |
| `GPG_PASSPHRASE` | **shell only** (refused in `.env` and on the make command line). passphrase for `GPG_SECRET_KEY_FILE` |
| `USER_PWD`, `ROOT_PWD` | **shell only** (refused in `.env` and on the make command line). passwords set at container start |
| `ALLOW_LOCAL_PUSH`, `ALLOW_GO_PUSH` | **command line or shell only** (refused in `.env`). allow a local `push-*` (CI is the publishing path) |
| `REGISTRY_OWNER` | **command line only** (refused in `.env`). image namespace (default: derived from the `origin` remote) |
| `REGISTRY_USER` | login for `make login` (default: `GITHUB_USER`, then `REGISTRY_OWNER`; the shell env and the command line win over `.env`) |
| `IMAGE_REGISTRY` | **command line only** (refused in `.env`). publish registry (default `ghcr.io`) |

## CI/CD

- **`CI`** ([`main.yml`](./.github/workflows/main.yml)) — builds, smoke-tests,
  scans, signs and publishes the **base + java + dotnet** images to GHCR. Pipeline:
  `changes` (paths-filter, `dotnet/**` included; changes outside the image/config paths — docs,
  LICENSE, … — skip every image/config gate; the secret scan always runs) →
  `static-check` (`make lint`, which includes the offline `check-dotnet-support`
  fixture tests; Trivy filesystem vuln scan), `secrets` (Trivy
  secret scan of the whole tree, markdown included, on every push and PR) and
  `config-check` (`make actionlint` + `make renovate-validate`) → the image build,
  which waits for `static-check` and `secrets`, so nothing builds or publishes while
  the secret scan is red. The build steps live in the reusable
  [`build-images.yml`](./.github/workflows/build-images.yml), called by `build-pr`
  on pull requests (token `contents: read`: it cannot push or sign) or by
  `build-publish` on pushes to `main` and `v*` tags (`packages: write`,
  `id-token: write`). Steps: probe GHCR write access with the job token (a PR must
  read DENIED, a publish run ALLOWED) → a secret-scan canary (a throwaway image
  holding a random MEDIUM-rated JWT and Slack webhook, never pushed, that the image
  secret scan must find) → build base + java → offline smoke test → Trivy image
  scans (OS-package CVEs, CRITICAL/HIGH; then secrets in the layers and the image
  config, all severities) → push (`:26.04` + `:latest` + `:sha-…`) → cosign keyless
  signing by digest → SBOM check (base, java) → dotnet: when its inputs changed,
  `make check-dotnet-support MODE=--pr` (a new GA line only warns; an index outage
  stops only dotnet/go, never the base/java publish) → build → smoke → Trivy scans →
  push → sign → SBOM check → build, smoke-test and secret-scan go. Push, sign
  and the SBOM check run only on a publish run in this repository
  (`AndriyKalashnykov/docker-ubuntu`). `ci-pass` is the single required status check.
  The **go** image is built and smoke-tested in CI but never published (local-only
  by policy). dotnet and go run after the base/java publish, so a dotnet- or
  go-only failure cannot block it. Each published image's index holds its SPDX SBOM
  (a BuildKit attestation), covered by the image's cosign signature; images
  published before the SBOM moved into the index have none.
- **.NET support lines** ([`dotnet-support.yml`](./.github/workflows/dotnet-support.yml))
  — weekly cron + `workflow_dispatch`: `make check-dotnet-support` (strict). Red
  means a line must be added to or dropped from `dotnet/.mise.toml`.
- **Cleanup runs** ([`cleanup-runs.yml`](./.github/workflows/cleanup-runs.yml))
  — weekly prune of old workflow runs via the `gh` CLI.

Dependency updates are handled by **Renovate** (`renovate.json`): the Ubuntu base
tag (+ pinned digest), GitHub Action SHAs, the mise `ARG`, every mise-pinned tool,
the Makefile lint images (tag + digest), the CI Trivy CLI (`TRIVY_CLI_VERSION`)
and the CI SBOM generator (`SBOM_GENERATOR`, tag + digest; merged by hand).
The .NET SDK lines in `dotnet/.mise.toml` are a TOML array the mise manager cannot
track (unsupported-datasource), so each line carries
`# renovate: datasource=dotnet-version depName=dotnet-sdk`, read by a regex custom
manager; they bump in their own `dotnet sdk` group after a 3-day hold, within their
own major only. Major updates are disabled on purpose: enabled, Renovate proposed
10.0.405 → 11.0.100, a duplicate 11 line the smoke would pass. A new GA line or an
EOL line is a manual edit, flagged by `make check-dotnet-support`.

### Verify a published image signature

Images are signed keyless via cosign (Sigstore OIDC). Verify with:

```bash
cosign verify ghcr.io/andriykalashnykov/docker-ubuntu-base:26.04 \
  --certificate-identity-regexp '^https://github\.com/AndriyKalashnykov/docker-ubuntu/\.github/workflows/build-images\.yml@refs/(heads/main|tags/v.*)$' \
  --certificate-github-workflow-repository AndriyKalashnykov/docker-ubuntu \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Keep `--certificate-github-workflow-repository`: the signing identity is the
reusable `build-images.yml`, which any public repository can call, and this flag is
what proves the signature came from a run in this repository.

To read an image's SBOM, verify it as above (here `docker-ubuntu-java:26.04`), take
the digest it verified (`.[0].critical.image."docker-manifest-digest"` in its JSON
output) and read the SBOM by that digest, never by tag:

```bash
docker buildx imagetools inspect ghcr.io/andriykalashnykov/docker-ubuntu-java@sha256:<verified digest> \
  --format '{{ json .SBOM.SPDX }}' > sbom.spdx.json
```

Images signed before the build moved into `build-images.yml` carry the `main.yml`
identity; verify those with the same command and this regexp instead:
`'^https://github\.com/AndriyKalashnykov/docker-ubuntu/\.github/workflows/main\.yml@refs/(heads/main|tags/v.*)$'`.

## License

[MIT](./LICENSE)
