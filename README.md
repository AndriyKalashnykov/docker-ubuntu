[![CI](https://github.com/AndriyKalashnykov/docker-ubuntu/actions/workflows/main.yml/badge.svg)](https://github.com/AndriyKalashnykov/docker-ubuntu/actions/workflows/main.yml)
[![Hits](https://hits.sh/github.com/AndriyKalashnykov/docker-ubuntu.svg?view=today-total&style=plastic)](https://hits.sh/github.com/AndriyKalashnykov/docker-ubuntu/)
[![License: MIT](https://img.shields.io/badge/License-MIT-brightgreen.svg)](https://opensource.org/licenses/MIT)
[![Renovate enabled](https://img.shields.io/badge/renovate-enabled-brightgreen.svg)](https://app.renovatebot.com/dashboard#github/AndriyKalashnykov/docker-ubuntu)

# Ubuntu Dev-Container Images

Disposable Ubuntu 26.04 development containers: a **base** image with a DevOps toolchain
and **java**, **go** and **dotnet** variants built on it. Every mise-managed tool is
pinned and kept current by Renovate; the Docker engine and apt packages are not pinned.
What is pinned where: [TOOLING.md](./TOOLING.md).

## Images

| Image | Adds | Get it |
|-------|------|--------|
| `docker-ubuntu-base` | kubectl, helm, kustomize, k9s, kind, flux and more; git, gpg; Docker and podman (off until [opted in](#containers-inside-a-dev-container-docker-and-podman)) | published |
| `docker-ubuntu-java` | Java 25 LTS (Temurin), Maven, Gradle | published |
| `docker-ubuntu-dotnet` | every Microsoft-supported .NET SDK line; the newest is the default | published |
| `docker-ubuntu-go` | Go, dlv, goreleaser, kubebuilder, goose, swag | published |

Published images: `ghcr.io/andriykalashnykov/docker-ubuntu-<image>:26.04`, linux/amd64 only.

No image runs a PostgreSQL server. `psql` and `pg_dump` are in every image (base's
`postgresql-client`). Run the server as its own container: Testcontainers, or
`docker run postgres` inside `make run-go DOCKER_SOCKET=1`
([root on your host](#containers-inside-a-dev-container-docker-and-podman)).

## Prerequisites

| Requirement | Needed for |
|-------------|------------|
| [Docker](https://docs.docker.com/get-docker/) with BuildKit | everything |
| Linux, GNU make 4.3+, bash 4+ | the `make` targets (on macOS use the `docker run` commands below) |
| a clone whose `origin` is on GitHub | `build-*`/`run-*` derive the image namespace from it; otherwise pass `REGISTRY_OWNER=<owner>` |
| Python 3.11+ | `make lint`, `make ci`, `smoke-*`, `check-dotnet-support` |
| [`gh`](https://cli.github.com/), logged in (optional) | your GitHub login and, with `TRUST_CONTAINER=1`, your token inside `run-*` |

## Quick start

Open a project as yourself, from the project's directory (this checkout at
`~/projects/docker-ubuntu`):

```bash
cd ~/projects/my-app
make -C ~/projects/docker-ubuntu run-java TRUST_CONTAINER=1 WORKSPACE="$PWD"
```

Expect a `bash` prompt in your project, at the same absolute path as on the host
(symlinks resolved: with a symlinked home you land in the real path); `git push` over
ssh and signed commits work as you. The first run pulls the image.

Make it one word: add this function to `~/.bashrc` or `~/.zshrc`, then run `dev` (java)
or `dev go`, `dev dotnet`, `dev base` in any project:

```bash
dev() { make -C "$HOME/projects/docker-ubuntu" "run-${1:-java}" TRUST_CONTAINER=1 WORKSPACE="$PWD"; }
```

> **Both settings give the container your rights.** `TRUST_CONTAINER=1`: any process
> in it can use your ssh and gpg keys and your `gh` token
> ([details](#identity-and-credentials)). `WORKSPACE`: it can write your project,
> including `.git/hooks` and `.git/config`, so code it puts there runs as you on the
> host the next time you run `git` or `make` in it. Use them only for containers you
> trust.

```bash
make run-java                     # no project, no forwarded keys: your git identity only
```

`run-*` opens `bash` in a `--rm` container: files outside `WORKSPACE` are deleted on
exit (what you do through `DOCKER_SOCKET=1` or `PODMAN_SOCKET=1` happens on the host
and stays). Without `WORKSPACE` it mounts no project files. A local image is never re-pulled;
update it with `docker pull ghcr.io/<owner>/docker-ubuntu-java:26.04` (`<owner>`: your
`origin` owner, lowercased).

A go image you built before go was published still has the PostgreSQL server. Replace
it with the published one:

```bash
make delete-go                    # remove the local go image
make run-go                       # pulls the published image (once CI has published go)
```

## Use it on a project

With `make run-* WORKSPACE=<dir>` ([Quick start](#quick-start)):

- Give an absolute directory below your home: `WORKSPACE="$PWD"` or
  `WORKSPACE="$HOME/projects/my-app"`. zsh does not expand `~` after `=`.
- Refused: projects outside your home, your home itself, its hidden directories
  (`~/.ssh`, `~/.config`), a path with whitespace, `*`, `?`, `[`, `,` or `"`, and
  `/home/user` or anything under it (the image user's home; if that is your home,
  build the image for another name: `make build-java USER_NAME=dev`).
- Set it on the make command line only, as `WORKSPACE=<dir>`. (`:=` works only for a
  value without `$`: make expands it first, and the result is ignored.) A `WORKSPACE`
  in your environment (Jenkins exports one) or in an exported `MAKEFLAGS` is ignored,
  with a warning.
- Linux hosts only, with GNU make 4.3 or newer (make reads its own argv from /proc);
  elsewhere WORKSPACE is ignored with a warning.
- Your project's `.mise.toml` pins apply inside it: a version the image lacks is
  downloaded the first time you run the tool (needs network; lost on exit, like every
  cache). If mise says the config is not trusted, run `mise trust` in the project.
- Each run starts with empty tool caches (`~/.m2`, the Go module cache, NuGet).

Without credentials (CI, macOS), plain `docker run`:

```bash
# Java
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 mvn -B package

# Go
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 go build ./...

# .NET
docker run --rm -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 dotnet build
```

- **uid.** The image user is `user`, uid 1000. Files land on your host as uid 1000, and
  forwarded agent sockets and mounted keys work only when your host uid matches. On another
  uid, build your own: `make build-java USER_UID=$(id -u) USER_GID=$(id -g)`. `--user`
  does not work: the toolchain under `/home/user` is unreachable (`mvn: not found`).
- **Caches.** Each `--rm` run starts with empty caches; keep them in named volumes:
  `-v m2:/home/user/.m2`, `-v gomod:/home/user/go/pkg/mod`, `-v nuget:/home/user/.nuget/packages`.
- **Go toolchain.** `GOTOOLCHAIN=local`: a `go.mod` that needs a newer Go fails instead
  of downloading one. Allow the download for one run with `-e GOTOOLCHAIN=auto`.
- **Credentials.** A bare `docker run` gets the placeholder identity and no keys or
  tokens; `make run-*` applies yours.

## Select a .NET SDK

With no `global.json`, `dotnet` uses the newest shipped SDK. To only target an older
framework, keep that SDK and set `<TargetFramework>net10.0</TargetFramework>`. To build
with an older line:

```bash
dotnet --list-sdks                                                   # the shipped SDKs
dotnet new globaljson --sdk-version 10.0.100 --roll-forward latestFeature
dotnet --version                                                     # expect 10.0.x
```

Keep `latestFeature`: the image ships one SDK per line, so a `global.json` with
`"rollForward": "disable"` on another feature band fails with
`A compatible .NET SDK was not found`.

## Identity and credentials

No image carries an identity or credential. `make run-*` applies yours at container start,
with defaults from your host:

| What | Default | With `TRUST_CONTAINER=1` |
|------|---------|--------------------------|
| git name / email | host `git config --global` | same |
| GitHub login (`GITHUB_USER`) | host `gh` login | same |
| SSH | throwaway key, new every start | your ssh-agent and `~/.ssh/id_*` keys (read-only) |
| git over HTTPS to github.com | `GITHUB_PAT`, if exported (needs `GITHUB_USER`: your `gh` login, or set it) | `GITHUB_PAT`, else your `gh` token |
| commit signing | off (`SIGN_COMMITS=1`: throwaway SSH key) | your gpg-agent, if a test signature succeeds |
| `GOPRIVATE` (`run-go`) | `github.com/<GITHUB_USER>` | same |

```bash
make run-go TRUST_CONTAINER=1                   # forward your agents, keys and gh token
GIT_USER_EMAIL=me@work.example make run-java    # override one value for one run
make run-go SIGN_COMMITS=1                      # sign with the throwaway key; prints its public key
(read -rs USER_PWD && export USER_PWD && make run-java)   # type the image user's password (not echoed)
```

> **`TRUST_CONTAINER=1`**: any process in the container can use your keys while it runs:
> ssh anywhere with any key in your agent, remove keys from your agent, sign, and
> **decrypt** anything encrypted to a GPG key whose passphrase is cached. The `gh` token
> can write to all your repositories. Use it only for containers you trust.

- `SIGN_COMMITS=1`: add the printed key on GitHub as a **Signing Key**, never as an
  authentication key. A new key is made on every start.
- Secrets (`GITHUB_PAT`, `GPG_PASSPHRASE`, `USER_PWD`, `ROOT_PWD`) come from your shell
  only: make refuses them in `.env` and on its command line.
- **Never** pass a secret as `docker build --build-arg` or as a command-line value: it
  lands in the image history and in `ps`.

GPG key-file fallback, signing details, passwords and bare `docker run`:
[docs/credentials.md](./docs/credentials.md).

## Containers inside a dev container (Docker and podman)

Every image has `docker`, `dockerd`, `podman`, `buildah` and `skopeo`, but they run nothing
in a plain `make run-*`. Each opt-in below works with every `run-*`, is on only for exactly
`1`, and is set in the shell or on the command line (never `.env`):
`make run-go DOCKER_SOCKET=1`.

**Three of the four make the container root on your host, and the fourth makes it you.**
Use them only for containers you would trust with that.

| Opt-in | What you get | Grants |
|--------|--------------|--------|
| `DOCKER_SOCKET=1` | your host's Docker daemon (needs a rootful engine) | **root on the host** |
| `PODMAN_SOCKET=1` | your host's rootless podman (`systemctl --user enable --now podman.socket`) | **your host account**: it can mount your home, so root the next time you use `sudo` or `docker` |
| `DOCKER_NESTED=1` | a separate `dockerd` inside (`--privileged`) | **root on the host** |
| `PODMAN_NESTED=1` | rootless podman containers inside | **root on the host** |

- With any opt-in on, leaving `TRUST_CONTAINER` off no longer protects your agents, keys
  and `gh` token: the container can read them from the host.
- Refused pairs: `DOCKER_SOCKET` with `DOCKER_NESTED`, and `PODMAN_SOCKET` with
  `PODMAN_NESTED`.

Socket paths, start-up wait and errors: [docs/containers.md](./docs/containers.md#troubleshooting).

## Configuration

All optional. Precedence: make command line, then shell (an empty export switches a value
off), then `.env`, then the default. Copy [`.env.example`](.env.example) to `.env` for the
values marked `.env`; make refuses the whole file on any bad line.

| Variable | Default | Set in |
|----------|---------|--------|
| `GIT_USER_NAME`, `GIT_USER_EMAIL` | host `git config --global` | `.env`, shell, command line |
| `GITHUB_USER` | host `gh` login | `.env`, shell, command line |
| `GPG_SIGNING_KEY` | host `user.signingkey` | `.env`, shell, command line |
| `SIGN_COMMITS` | off | `.env`, shell, command line |
| `GOPRIVATE` | `github.com/<GITHUB_USER>` | `.env`, shell, command line |
| `USER_UID`, `USER_GID`, `USER_NAME` | `1000`, `1000`, `user` (builds only) | `.env`, shell, command line |
| `REGISTRY_USER` | `GITHUB_USER`, then the owner | `.env`, shell, command line |
| `WORKSPACE` | none | command line only |
| `TRUST_CONTAINER` | off | shell, command line |
| `DOCKER_SOCKET`, `PODMAN_SOCKET`, `DOCKER_NESTED`, `PODMAN_NESTED` | off | shell, command line |
| `GPG_SECRET_KEY_FILE`, `GPG_OWNERTRUST_FILE` | none | shell, command line |
| `ALLOW_LOCAL_PUSH` | off | shell, command line |
| `GITHUB_PAT`, `GPG_PASSPHRASE`, `USER_PWD`, `ROOT_PWD` | none | shell only |
| `REGISTRY_OWNER` | the `origin` owner | command line only |
| `IMAGE_REGISTRY` | `ghcr.io` | command line only |

## Development

`make help` lists every target.

```bash
make lint                          # hadolint, script checks, .env loader tests
make ci                            # lint + actionlint + renovate-validate + build and smoke all four images
make build-all                     # build base, go, java, dotnet
make smoke-java                    # build java and check every pinned tool runs at its version
make delete-java                   # remove only this repo's java image
```

> **`make cleanup` is HOST-WIDE.** After this repo's images it removes every `<none>`
> image, exited container, non-default bridge network and dangling volume on the host,
> whoever created them, then runs `docker builder prune -af`. A removal that fails,
> such as a network still in use, stops it there.

## CI/CD

[`main.yml`](./.github/workflows/main.yml) runs on pull requests, pushes to `main` and `v*` tags:

- Every run: a Trivy secret scan of the whole repository, and `ci-pass`, the single
  required check.
- When image inputs or `docs/` change (always on a tag): `make lint`; the Trivy
  filesystem vulnerability scan runs only when image inputs change. A change to
  `README.md` alone runs only the secret scan.
- When image inputs change (always on a tag): all four images are built, smoke-tested
  offline (every pinned tool at its version) and secret-scanned. base and dotnet also
  fail on a fixable CRITICAL/HIGH CVE in OS packages (java and go add none to base's,
  which CI checks, so the base scan covers them); language packages inside the images (Maven, Go modules, NuGet)
  are not CVE-gated.
- Push to `main` that changes image inputs, or any `v*` tag (this repository only):
  all four are pushed as `:sha-<7>` (and, from `main` only, pointed to by `:26.04`
  and `:latest`, after `cosign verify` accepts the signature), cosign keyless-signed
  by digest, with an SPDX SBOM in the image index. The run then fails if any of the
  four packages cannot be pulled anonymously (make it public in its GitHub package
  settings).
  Pull requests never push or sign.
  `:sha-<7>` is uploaded once per commit; a re-run never re-uploads it, and
  `:26.04`/`:latest` are pointed at its digest. A re-run of the same commit (a
  retried job, or the `v*` tag of a commit `main` already published) does not push
  again: it reuses the digest `:sha-<7>` already has (only when that image's
  `org.opencontainers.image.revision` label is this commit) and builds java and
  dotnet and go on that published base. `:26.04`/`:latest` move only forward in `main`'s
  history, and only after `:sha-<7>` is signed: only when the commit they point at
  now (their image's revision label) is an ancestor of this run's commit, asked of
  GitHub's compare API (a tag that does not exist yet, or whose image predates the
  label, is moved). Re-running an
  older commit, a diverged history or an unknown commit publishes `:sha-<7>` alone
  and leaves them where they are (the run shows a warning); a run that a docs-only
  push overtook still moves them, since that push publishes nothing. A `v*` tag run
  never moves them. Publishes run one at a time.

Verify a published image, then read its SBOM by the verified digest (never by tag):

```bash
ref=ghcr.io/andriykalashnykov/docker-ubuntu-java
d=$(cosign verify "$ref:26.04" \
  --certificate-identity-regexp '^https://github\.com/AndriyKalashnykov/docker-ubuntu/\.github/workflows/build-images\.yml@refs/(heads/main|tags/v.*)$' \
  --certificate-github-workflow-repository AndriyKalashnykov/docker-ubuntu \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  | jq -r '.[0].critical.image."docker-manifest-digest"')
docker buildx imagetools inspect "$ref@$d" --format '{{ json .SBOM.SPDX }}' > sbom.spdx.json
```

Keep `--certificate-github-workflow-repository`: any public repository can call the
reusable `build-images.yml`, and this flag proves the signature came from this one.
Images signed before that workflow existed carry the `main.yml` identity: use
`'^https://github\.com/AndriyKalashnykov/docker-ubuntu/\.github/workflows/main\.yml@refs/(heads/main|tags/v.*)$'`.
Images published before the SBOM moved into the index have none: the command prints `null`.

## License

[MIT](./LICENSE)
