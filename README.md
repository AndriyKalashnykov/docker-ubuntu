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
are not). Published images are scanned, signed and smoke-tested in
[CI](#cicd).

**Contents:** [Image hierarchy](#image-hierarchy) · [Prerequisites](#prerequisites) ·
[Quick start](#quick-start) ·
[Containers inside a dev container](#containers-inside-a-dev-container-docker-and-podman) ·
[Identity and credentials](#identity-and-credentials) ·
[Shell profile](#shell-profile-and-per-language-settings) ·
[Build an app inside the container](#build-a-java-go-or-net-app-inside-the-container) ·
[Select a .NET SDK](#select-a-net-sdk) · [Environment variables](#environment-variables) ·
[Make targets](#make-targets) · [CI/CD](#cicd) · [License](#license)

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

Tool versions are pinned in `base/.mise.toml` (plus `java/`, `go/`, `dotnet/`);
inside a container, `mise ls` lists them. Pinning and update strategy:
[TOOLING.md](./TOOLING.md).

## Prerequisites

To run a published image you need only [Docker](https://docs.docker.com/get-docker/)
on `linux/amd64` (on Apple Silicon add `--platform linux/amd64` to `docker run`;
it runs under emulation, untested). `make run-*`
additionally needs a clone on a Linux host:

| Requirement | Notes |
|-------------|-------|
| [GNU Make](https://www.gnu.org/software/make/) 4.3+, bash 4+ | macOS `/bin/bash` 3.2 is refused; on macOS use plain `docker run` |
| [Git](https://git-scm.com/), a clone with a GitHub `origin` remote | the image namespace comes from `origin` (or pass `REGISTRY_OWNER=<owner>`); your identity from `git config --global` |
| GNU `stat`, `$XDG_RUNTIME_DIR` | used by `run-*` (without `$XDG_RUNTIME_DIR`, `/dev/shm`) |
| `gh`, logged in (optional) | your GitHub login; with `TRUST_CONTAINER=1` also the `gh` token |
| `gpg` with `user.signingkey` (optional) | commit signing through your forwarded gpg-agent (`TRUST_CONTAINER=1`) |
| rootless podman with `podman.socket` (optional) | only for `PODMAN_SOCKET=1` |

Building and linting need more: see [Make targets](#make-targets).

## Quick start

### Without a clone

- **Published:** `base`, `java` and `dotnet` at
  `ghcr.io/andriykalashnykov/docker-ubuntu-<image>`, anonymous pull. `go` is not
  published: build it from a clone (`make build-go`).
- **Platform:** `linux/amd64` only (on Apple Silicon add `--platform linux/amd64`
  to `docker run`; it runs under emulation, untested). Images are 4-8 GB unpacked.
- **Tags:** `:26.04` and `:latest` move with every image change merged to `main`
  and every `v*` tag;
  `:sha-<7-char commit>` and `@sha256:…` name one build.
- **Retention:** GHCR keeps only recent versions, so an old `sha-` tag or digest
  stops resolving. Copy an image you must keep into your own registry.

```bash
docker run --rm -it ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04
```

You get a `bash` shell with the toolchain, the placeholder git identity
(`user <user@test.com>`) and no keys. The time zone is `America/New_York`; pass
`-e TZ=UTC` to change it.

### With a clone

```bash
git clone https://github.com/AndriyKalashnykov/docker-ubuntu.git && cd docker-ubuntu
make run-java                   # your git identity applied
make run-java TRUST_CONTAINER=1 # + your ssh-agent, gpg-agent signing, ~/.ssh keys and gh token
make build-go && make run-go
make run-java DOCKER_SOCKET=1   # + docker inside, using your host's Docker: root on the host
```

When the image is not local, `run-*` pulls it first (`run: … is not local; pulling
it`, then `run: pulled <image>@sha256:…`). An image you already have is never re-pulled;
update it with `docker pull ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04`.

`run-*` opens an interactive `bash` with the full toolchain on `PATH`. It mounts
only a private tmpfs for your credentials; to work on a project, mount it with
[`docker run -v`](#build-a-java-go-or-net-app-inside-the-container). `run-go` also
mounts make's working directory (the clone, unless you run make from elsewhere with
`-f`) at `~/host_launchdir` and names the container `docker-ubuntu-go`, so one runs
at a time.

If it fails:

- `docker image ls failed … is the Docker daemon running?`: start it
  (`sudo systemctl enable --now docker`).
- `docker pull … failed`: docker's own error is printed above it. The images are
  `linux/amd64` only; `denied` on an anonymous pull usually means a stale GHCR
  login (`docker logout ghcr.io`). Or build the image: `make build-java`.
- `cannot read DEV_UID/DEV_GID/DEV_USER from image … (built from an older base?)`:
  the local image is too old: `docker pull -- <image>` or rebuild
  (`make build-java`, …).
- In a fork, the namespace is your own and holds no images: add
  `REGISTRY_OWNER=andriykalashnykov` to use the published ones, or build your own.

## Containers inside a dev container (Docker and podman)

Every image has `docker` and `dockerd`, plus `podman`, `buildah` and `skopeo`. In a
plain `make run-*` none of them can run a container: there is no Docker daemon, and
podman fails with `cannot clone: Operation not permitted`. Four opt-ins make them
usable on every `run-*`. Each is on only for exactly `1` (empty or `0` is off; any
other value is refused). Set it per run on the command line; `.env` refuses it,
and do not export it from a shell profile.

**Three of the four make the container root on your host, and the fourth makes it
you.** Use them only for containers you would trust with that.

| Opt-in | What you get inside | What it grants | Host needs |
|--------|---------------------|----------------|------------|
| `DOCKER_SOCKET=1` | `docker` uses your **host's** daemon: containers you start are siblings on the host, and paths and ports you give it refer to the host | **root on the host** | a local rootful Docker engine; the socket of your current `docker context`, or `DOCKER_SOCKET_PATH` |
| `PODMAN_SOCKET=1` | `podman` (as `podman --remote`) uses your host's **rootless** podman | **your host account**: it can mount your home, and so root on the host the next time you use `sudo` or `docker` | `systemctl --user enable --now podman.socket`, or `PODMAN_SOCKET_PATH` |
| `DOCKER_NESTED=1` | a **separate** `dockerd` inside; its images and containers are deleted on exit | **root on the host** (`--privileged` plus passwordless `sudo`) | nothing beyond Docker |
| `PODMAN_NESTED=1` | rootless `podman` runs its own containers inside; storage is deleted on exit | **root on the host** (`CAP_SYS_ADMIN` unconfined lets `sudo` write host-global `/proc/sys`) | `/dev/net/tun`; tested on rootful Docker on Ubuntu |

Each active opt-in prints one stderr line at start ending in what it grants. With
any of them on, `TRUST_CONTAINER` off no longer protects your agents, keys and
`gh` token: the container can read them from the host, and the start-up notice says
so.

`DOCKER_SOCKET=1` with `DOCKER_NESTED=1` is refused (both own
`/var/run/docker.sock`), as is `PODMAN_SOCKET=1` with `PODMAN_NESTED=1` (every
podman call would go to the host). Other combinations are allowed (untested).

Nested engines do not inherit the host's registry trust, credentials or mirrors
(`/etc/docker/certs.d`, `~/.docker/config.json`): log in and add CAs inside. Each
`DOCKER_NESTED` run starts with no images and re-pulls them, which counts against
registry rate limits.

**What is tested.** The smoke test runs `DOCKER_NESTED` and `PODMAN_NESTED` offline
(`--network none`) in every image, building and running a container; pulls and
outbound networking from nested containers are untested. `DOCKER_SOCKET` and
`PODMAN_SOCKET` are tested for their flags and refusals only: no test starts a
container through them.

**Troubleshooting.**

- `docker info failed`: with `DOCKER_SOCKET=1` or `PODMAN_SOCKET=1`, the Docker
  daemon is not running (`sudo systemctl enable --now docker`), or `docker` is the
  podman-docker shim, which these opt-ins do not support.
- `no socket there` for `DOCKER_SOCKET_PATH`: nothing at that path is a socket.
  Check `DOCKER_SOCKET_PATH`, or the current context with `docker context ls`.
- `is not a local unix socket` or `cannot read the current docker context endpoint`:
  `run-*` needs a local daemon: `docker context use default`. Do not point
  `DOCKER_SOCKET_PATH` at a local socket while the context is remote: the remote
  daemon mounts its own file at that path.
- `no socket there` for `PODMAN_SOCKET_PATH`, or `XDG_RUNTIME_DIR is empty`: run
  `systemctl --user enable --now podman.socket` in a login session, or pass
  `PODMAN_SOCKET_PATH`.
- `rootless or userns-remapped Docker engine is not supported yet`: the socket
  opt-ins need a rootful engine; the nested ones are untested on a rootless one.
- A socket path that is not absolute, or has `:` or `,`, whitespace or `* ? [`, is
  refused: move the socket or
  symlink it.
- Restarted the host daemon or `podman.socket`? Restart the container.
- `has no DEV_NESTED_OPTINS=1`: the image predates the nested opt-ins. Rebuild it
  (`make build-java`, …) or update it (`docker pull -- <image>`); if `run-*` has
  just pulled it, build it locally.
- `DOCKER_NESTED=1` and `dockerd exited before it was ready` or `did not come up
  within Ns`: read `/var/log/dockerd-nested.log` inside. Wait longer with
  `DOCKERD_WAIT_SECONDS=60` (`0`-`9999`, default 20). With `0` it does not wait, so
  the first `docker` command may find no socket yet.
- Docker Desktop for Linux: untested; likely fails (the socket path is inside
  Desktop's VM).
- `PODMAN_SOCKET=1` and a podman version mismatch (untested): compare
  `podman --version` inside with `podman version` on the host.

## Identity and credentials

**No image carries an identity or a secret.** The git identity in every image is
the placeholder `user <user@test.com>` and every account is password-locked. Yours
are applied **at container start** by every `make run-*`, with defaults from your
host, so with `git config --global`, `gh` and (for signing) `user.signingkey` set
up there is nothing to set:

| What | Default | With `TRUST_CONTAINER=1` |
|------|---------|--------------------------|
| git name / email | your `git config --global user.name` / `user.email` | same |
| GitHub login (`GITHUB_USER`) | the account `gh` is logged into | same |
| SSH | a throwaway per-container key, new at every start | your ssh-agent, forwarded; your `~/.ssh/id_{ed25519,ecdsa,rsa}` keys, read-only |
| git over HTTPS to github.com | `GITHUB_PAT`, if exported and `GITHUB_USER` is known | `GITHUB_PAT`, else your `gh` login token |
| commit signing | off; `SIGN_COMMITS=1` signs with the throwaway SSH key | through your gpg-agent, if a test signature succeeds at start |
| `GOPRIVATE` (go) | `github.com/<GITHUB_USER>` | same |
| passwords | accounts locked (passwordless `sudo` works) | same |

With your own SSH key (forwarded agent or mounted key) and no PAT, git rewrites
`https://github.com/` to SSH, so HTTPS clone URLs use your key.

```bash
make run-go                                    # your identity only
make run-go TRUST_CONTAINER=1                  # + your agents, ~/.ssh keys and gh token
GIT_USER_EMAIL=me@work.example make run-java   # override one value for one run
GPG_SIGNING_KEY= make run-go TRUST_CONTAINER=1 # forward ssh, but no commit signing
make run-go SIGN_COMMITS=1                     # nothing forwarded; sign with a throwaway key
```

**What `TRUST_CONTAINER=1` exposes.** Your private keys stay on the host, but any
process in the container can *use* them while it runs: ssh anywhere with any key in
your agent (and remove keys from it), sign, and **decrypt** anything encrypted to a
GPG key whose passphrase is cached. The `gh` token can write to all your
repositories. Turn it on per run, for containers you trust; do not export it from a
shell profile. A
[container opt-in](#containers-inside-a-dev-container-docker-and-podman) exposes
the same whatever this setting.

Forwarded ssh/gpg agent sockets and mounted key files (mode 0600) work only when
your host uid is the image user's (1000 in the published images); see
[host uid](#build-a-java-go-or-net-app-inside-the-container).

**Signing.** With your gpg-agent forwarded, signing happens on the host (a
passphrase prompt, if any, appears in your desktop session). A missing pinentry or
an uncached passphrase leaves commits unsigned instead of failing them. On a host
without a gpg-agent, use a key file (its own opt-in, no `TRUST_CONTAINER` needed):

```bash
rm -f ~/gpg-secret.key   # umask protects only a NEW file; delete it again when done
k=$(git config --global user.signingkey); [ -n "$k" ] || echo "set user.signingkey first" >&2
[ -n "$k" ] && (umask 077; gpg --export-secret-keys --armor "$k" > ~/gpg-secret.key)
printf 'gpg passphrase: '; read -rs GPG_PASSPHRASE; echo
export GPG_PASSPHRASE GPG_SECRET_KEY_FILE=~/gpg-secret.key
make run-go
```

**`SIGN_COMMITS=1`** signs with the container's throwaway SSH key (git SSH signing:
no gpg-agent, nothing expires), also from `docker exec` shells. At start it prints
the key; GitHub shows the commits as **Verified** only if you add that key under
Settings > SSH and GPG keys as a **Signing Key** (grants no repository access;
never add it as an authentication key). Every container start, `docker restart`
included, makes a new key to register. It needs a real git identity and applies
only when nothing else signs: a forwarded gpg-agent, a GPG key file, or your own
SSH key (forwarded agent or mounted `~/.ssh` key) wins, with a notice except for
the key file.

**Passwords.** The images set no password. To set one for a run (shell only, never
`.env`; applied with `chpasswd` on stdin):

```bash
printf 'user password: '; read -rs USER_PWD; echo
printf 'root password: '; read -rs ROOT_PWD; echo
export USER_PWD ROOT_PWD
make run-base
```

The hash lands in the container's `/etc/shadow`, so a `docker commit` of that
container captures it.

**Where secrets go.** They reach the container only as read-only file mounts, never
as `-e` or argv, and are copied to a private tmpfs (`/run/docker-ubuntu`, which
`make run-*` mounts) that `docker commit` does not capture. Without that tmpfs (a
bare `docker run`) only your git name and email are applied, and if you offered
more, it prints the exact `--tmpfs` flag to add. Inside the container nothing is
written to `/dev/shm`; on the host, `make run-*` stages secrets in
`$XDG_RUNTIME_DIR` (or `/dev/shm`) and deletes them on exit. If `make run-*` is
killed hard (SIGKILL, OOM, power loss), delete the leftover `docker-ubuntu.*` dir
there, or reboot.

> **Never** pass a secret as `docker build --build-arg` or a value on a command
> line: it lands in the image history and in `ps`.

## Shell profile and per-language settings

`base/profile/` is the shared profile (`.bashrc`, aliases, `.gitconfig`, global
excludes, ssh config) every image inherits; a variant adds `~/.bashrc.d/*.sh`.

| Image | Settings |
|-------|----------|
| go | `GOTOOLCHAIN=local` (the pinned Go; a `go.mod` that needs a newer one fails clearly, `GOTOOLCHAIN=auto` per run overrides), `GOBIN=~/go/bin` on `PATH` |
| java | `~/.gradle/gradle.properties`: build cache and parallel builds on |
| dotnet | `~/.dotnet/tools` on `PATH` (`dotnet tool install -g`), `dotnet` tab completion |

## Build a Java, Go or .NET app inside the container

Mount your project and run the toolchain from any working directory. A bare
`docker run` has the placeholder identity (or pass `-e GIT_USER_NAME`/`-e GIT_USER_EMAIL`)
and no SSH key, PAT or signing.

```bash
# Java (the pinned JDK, Maven and Gradle: see java/.mise.toml)
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 mvn -B package

# Go: run make build-go in your docker-ubuntu clone first, then cd to your project
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 go test ./...

# .NET (a bare `dotnet` uses the newest SDK)
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 dotnet build

# …or an interactive shell with your project mounted:
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 bash
```

**Host uid.** The image user is `user` (uid 1000), so files land on the host as
uid 1000. On another uid, build the images with yours:
`make build-java USER_UID=$(id -u) USER_GID=$(id -g)` (`--user` with another uid
runs the command, but cannot reach the toolchain under `/home/user`). A fork's go
image is tagged `ghcr.io/<your-owner>/docker-ubuntu-go:26.04`.

Each `--rm` run starts with empty Maven, Go and NuGet caches; keep them in named
volumes (they start out owned by the image user): `-v m2:/home/user/.m2`,
`-v gomod:/home/user/go/pkg/mod`, `-v nuget:/home/user/.nuget/packages`.
`make cleanup` deletes them.

## Select a .NET SDK

The dotnet image ships one SDK per Microsoft-supported major line; with no
`global.json`, `dotnet` runs the newest. To only *target* an older line, keep the
default SDK and set e.g. `<TargetFramework>net10.0</TargetFramework>`. To build
with the 10 SDK, inside the dotnet container in your project:

```bash
dotnet --list-sdks
dotnet new globaljson --sdk-version 10.0.100 --roll-forward latestFeature
dotnet --version   # expect the shipped 10.0.x SDK
```

`latestFeature` survives SDK bumps; an exact pin to a version from
`dotnet --list-sdks` works until that line is bumped. A `global.json` that pins a
feature band the image does not ship with roll-forward disabled fails with
`A compatible .NET SDK was not found`.

## Environment variables

All optional. Precedence: make command line > shell env (an empty export switches a
value off) > `.env` (only keys [`.env.example`](.env.example) lists) > default.

| Variable | Purpose |
|----------|---------|
| `GIT_USER_NAME`, `GIT_USER_EMAIL` | git identity in `run-*` (default: host `git config --global`) |
| `GITHUB_USER` | GitHub login for the HTTPS credential (default: host `gh` login) |
| `GPG_SIGNING_KEY` | signing key for the forwarded gpg-agent (default: host `user.signingkey`) |
| `TRUST_CONTAINER` | **command line or shell only**. `1` forwards your ssh-agent, gpg-agent, `~/.ssh` keys and `gh` token |
| `DOCKER_SOCKET`, `PODMAN_SOCKET`, `DOCKER_NESTED`, `PODMAN_NESTED` | **command line or shell only**. [Containers inside](#containers-inside-a-dev-container-docker-and-podman) |
| `DOCKER_SOCKET_PATH`, `PODMAN_SOCKET_PATH` | **command line or shell only**. Host socket to forward, local daemon only (default: the current `docker context`'s socket; `$XDG_RUNTIME_DIR/podman/podman.sock`) |
| `DOCKERD_WAIT_SECONDS` | **command line or shell only**. `DOCKER_NESTED=1` only: seconds to wait for the inner dockerd, `0`-`9999` (default 20) |
| `SIGN_COMMITS` | `1` signs commits with the container's throwaway SSH key |
| `GPG_SECRET_KEY_FILE`, `GPG_OWNERTRUST_FILE` | **command line or shell only**. GPG key file for hosts without a gpg-agent |
| `GOPRIVATE` | `run-go` only: private module paths, comma-separated (default: `github.com/<GITHUB_USER>`) |
| `USER_UID`, `USER_GID`, `USER_NAME` | build time: the image user `make build-*` creates (default `1000`/`1000`/`user`, as published). Set to `$(id -u)`/`$(id -g)` and rebuild if your host uid differs; `run-*` reads them from the image |
| `GITHUB_PAT` | **shell only**. git's HTTPS credential in `run-*` |
| `GH_TOKEN`, `GITHUB_TOKEN` | not used by `run-*`; refused in `.env` and on the make command line so a token never lands in a file or `ps` |
| `GPG_PASSPHRASE` | **shell only**. passphrase for `GPG_SECRET_KEY_FILE` |
| `USER_PWD`, `ROOT_PWD` | **shell only**. passwords set at container start |
| `REGISTRY_OWNER` | **command line only**. image namespace (default: from the `origin` remote) |

"Shell only" values are refused in `.env` and on the make command line (visible in
`ps`). The publishing variables (`ALLOW_LOCAL_PUSH`, `ALLOW_GO_PUSH`,
`REGISTRY_USER`, `IMAGE_REGISTRY`) are in [CLAUDE.md](./CLAUDE.md).

## Make targets

| Target | Description |
|--------|-------------|
| `help` | List every target, including CI and maintainer ones |
| `run-base`, `run-java`, `run-go`, `run-dotnet` | Run the image with your identity, pulling it if it is not local ([opt-ins](#containers-inside-a-dev-container-docker-and-podman)) |
| `build-base`, `build-java`, `build-go`, `build-dotnet` | Build an image locally (each variant builds base first) |
| `build-all` | Build base + go + java + dotnet |
| `delete-base`, `delete-java`, `delete-go`, `delete-dotnet` | Delete this repo's image locally |
| `cleanup` | Host-wide Docker cleanup (see below) |

> **`make cleanup` is HOST-WIDE.** After this repo's images it removes, whoever
> created them: every `<none>` image, every exited container, every non-default
> bridge network (kind's included), every volume no container uses (named
> caches such as `m2`, `gomod`, `nuget` included) and the whole build cache. Use
> `make delete-*` to remove only this repo's images. If a network is still in use,
> or a `<none>` image is used by a running container, cleanup stops there and skips
> the remaining steps.

Building, linting and smoke-testing (`make ci`) need Docker with BuildKit and
Python 3.11+; `make check-dotnet-support` also needs `curl` and network. Publishing
is CI's job: [CLAUDE.md](./CLAUDE.md) covers the maintainer targets.

## CI/CD

[`main.yml`](./.github/workflows/main.yml) lints, builds and smoke-tests every
image on each pull request and push, Trivy-scans base, java and dotnet for
CRITICAL/HIGH OS-package CVEs (language packages inside the images, e.g. NuGet or
Maven jars, are not gated) and every image for secrets. On a push to `main` or a
`v*` tag it publishes base, java and dotnet to GHCR (`:26.04`, `:latest`,
`:sha-<7>`), cosign-signed, each with an SPDX SBOM in its image index. go is built
and tested, never published. Pipeline detail: [CLAUDE.md](./CLAUDE.md#ci).

### Verify a published image and read its SBOM

Needs cosign v3 or newer and `jq`. This verifies the signature, then pulls and reads
the SBOM by the verified digest (a tag can move between the two; the signature
covers the SBOM):

```bash
img=ghcr.io/andriykalashnykov/docker-ubuntu-java   # or -base, -dotnet
digest=$(cosign verify "$img:26.04" \
  --certificate-identity-regexp '^https://github\.com/AndriyKalashnykov/docker-ubuntu/\.github/workflows/build-images\.yml@refs/(heads/main|tags/v.*)$' \
  --certificate-github-workflow-repository AndriyKalashnykov/docker-ubuntu \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  | jq -r '.[0].critical.image."docker-manifest-digest"')
case "$digest" in
  sha256:*)
    echo "verified: $img@$digest"
    docker pull "$img@$digest"
    docker buildx imagetools inspect "$img@$digest" --format '{{ json .SBOM.SPDX }}' > sbom.spdx.json ;;
  *) echo "NOT verified" >&2 ;;
esac
```

The identity regexp pins the signing workflow and ref (`main` or a `v*` tag). Keep
`--certificate-github-workflow-repository`: any public repository can call
`build-images.yml`, and this flag proves the run was in this one. Images signed
before the build moved into `build-images.yml` verify with `main\.yml` in its place.
Images published before the SBOM moved into the index have none (`sbom.spdx.json`
holds `null`).

## License

[MIT](./LICENSE)
