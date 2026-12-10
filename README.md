[![CI](https://github.com/AndriyKalashnykov/docker-ubuntu/actions/workflows/main.yml/badge.svg)](https://github.com/AndriyKalashnykov/docker-ubuntu/actions/workflows/main.yml)
[![Hits](https://hits.sh/github.com/AndriyKalashnykov/docker-ubuntu.svg?view=today-total&style=plastic)](https://hits.sh/github.com/AndriyKalashnykov/docker-ubuntu/)
[![License: MIT](https://img.shields.io/badge/License-MIT-brightgreen.svg)](https://opensource.org/licenses/MIT)
[![Renovate enabled](https://img.shields.io/badge/renovate-enabled-brightgreen.svg)](https://app.renovatebot.com/dashboard#github/AndriyKalashnykov/docker-ubuntu)

# Ubuntu Dev-Container Images — Reproducible DevOps Toolchain

A layered set of Ubuntu-based development-environment Docker images. A common
**base** image ships a broad cloud-native / DevOps toolchain (kubectl, helm,
kustomize, k9s, kind, flux, conftest, opa, Docker-in-Docker, …); the **java**,
**go** and **dotnet** variants build on it with their respective language stacks
(dotnet ships every Microsoft-supported .NET SDK line side by side). Every
tool version is pinned and reproducible via **mise** — see [TOOLING.md](./TOOLING.md).

Images are hadolint-linted, smoke-tested offline (every pinned tool runs at its
pinned version; a missing, wrong-version or unmapped tool fails the check),
Trivy-scanned (filesystem + image OS packages, plus a secret scan of the whole repo;
language packages inside images, e.g. the .NET SDK's own NuGet deps, are not gated), cosign
keyless-signed (base also gets an SBOM artifact), and published to GHCR through a
Renovate-managed GitHub Actions pipeline.

```text
$ make help
Usage: make COMMAND

Commands :

help                       - List available tasks on this project
check-env                  - Check that docker is installed
login                      - Log in to GHCR (uses GITHUB_PAT with write:packages)
lint                       - Lint Dockerfiles (hadolint) + script +x check + check-dotnet-support fixtures + image wiring (offline)
actionlint                 - Lint GitHub Actions workflows (actionlint + bundled shellcheck)
lint-scripts-exec          - Fail if any committed shell script lacks the +x bit
ci                         - Run local CI checks (lints + renovate config + build and smoke base/java/go/dotnet; not the online check-dotnet-support)
renovate-validate          - Validate renovate.json against the Renovate schema (pinned image)
smoke-image                - Smoke-test an already-built image (IMG=... MANIFESTS=...)
smoke-base                 - Run every base mise tool inside the built base image and check its pinned version
smoke-java                 - Same check for the java image (base + java tools)
smoke-go                   - Same check for the go image (base + go tools)
smoke-dotnet               - Same check for the dotnet image (base + every pinned .NET SDK + default = newest)
check-dotnet-support       - Fail when the pinned .NET lines differ from Microsoft's supported set (MODE=--pr: new GA line only warns)
check-image-wiring         - Fail if an image dir (*/.mise.toml) lacks its smoke-DIR target (in ci), CI smoke step or images paths-filter entry (part of lint)
check-dotnet-support-test  - Offline fixture tests for check-dotnet-support (every pass/fail arm; part of lint)
smoke-red                  - RED-prove the smoke check on throwaway broken images (needs base + java + dotnet built)
build-base-inline-cache    - Build remote cache for the base image
build-base                 - Build base image
run-base                   - Run base image
push-base                  - Push base image to a registry
delete-base                - Delete base image locally
build-java-inline-cache    - Build remote cache for the java dev image
build-java                 - Build java dev image
run-java                   - Run java dev image
push-java                  - Push java dev image to a registry
delete-java                - Delete java dev image locally
build-dotnet-inline-cache  - Build remote cache for the dotnet dev image
build-dotnet               - Build dotnet dev image (supported .NET SDK lines, default = newest)
run-dotnet                 - Run dotnet dev image
push-dotnet                - Push dotnet dev image to a registry
delete-dotnet              - Delete dotnet dev image locally
build-go                   - Build go dev image (no secrets — image is credential-free)
run-go                     - Run go dev image (DooD socket + runtime-injected SSH/GPG/PAT creds)
push-go                    - Push go dev image (BLOCKED by default — local-only by policy; set ALLOW_GO_PUSH=1)
delete-go                  - Delete go dev image locally
build-all                  - Build base + go + java + dotnet images
build-push-all             - Build and push the publishable images (base + java + dotnet; go is local-only)
cleanup                    - Cleanup docker images, containers, volumes, networks, build cache
```

## Image hierarchy

```text
ubuntu:26.04 (LTS)
  └─ docker-ubuntu-base   base + DevOps toolchain (mise-managed) + Docker-in-Docker
       ├─ docker-ubuntu-java   + Java 25 LTS / Maven / Gradle
       ├─ docker-ubuntu-go     + Go toolchain & dev CLIs, kubebuilder, goreleaser,
       │                         GPG, PostgreSQL
       └─ docker-ubuntu-dotnet + .NET SDKs: every supported major line side by side
                                 (11 STS = default, 10 LTS), ICU
```

The `java`, `go` and `dotnet` images are built `FROM ghcr.io/andriykalashnykov/docker-ubuntu-base`,
so `make build-java` / `make build-go` / `make build-dotnet` depend on `make build-base`.

## Tooling & versions

All CLI tools are managed by **[mise](https://mise.jdx.dev)** and pinned in
per-image `.mise.toml` files (`base/.mise.toml`, `java/.mise.toml`,
`go/.mise.toml`, `dotnet/.mise.toml`); the base OS (tag + digest) and mise itself are pinned via
Dockerfile `ARG`s, the host-side lint images (hadolint, actionlint, renovate) as
tag@digest in the Makefile, and the CI Trivy CLI as `TRIVY_CLI_VERSION` in
`main.yml`. Everything is kept current automatically by Renovate.
The full strategy and the list of what is/ isn't mise-managed is documented in
**[TOOLING.md](./TOOLING.md)**.

The **dotnet** image ships exactly the .NET SDK major lines Microsoft currently
supports (today 11 STS and 10 LTS; .NET 9 reached end of life on 2026-11-10 and is
not shipped) and drops a line once it is EOL. Patch bumps within a line are
automatic (Renovate); adding a new GA line or dropping an EOL one is a manual edit
of `dotnet/.mise.toml`, flagged by:

```bash
make check-dotnet-support    # fails if the pinned majors differ from the supported set
```

## Prerequisites

| Requirement | Notes |
|-------------|-------|
| [Docker](https://docs.docker.com/get-docker/) with BuildKit | `DOCKER_BUILDKIT=1` |
| GNU Make | drives all build/run/push targets |
| Python 3.11+ (`tomllib`) | reads the mise manifests: `smoke-*`, `lint`/`ci` (the `check-dotnet-support` fixture tests) and `check-dotnet-support` |
| `curl` + network | only for `make check-dotnet-support` (fetches Microsoft's `releases-index.json`) |
| `GITHUB_PAT` (write:packages) | only for `make login` / `push-*` to GHCR |

**All four images build with no host secrets** — the filesystem is credential-free.
For the **go** image, the operator's credentials are injected **at container start**
by `make run-go` (never baked into the image): an SSH key pair at
`~/.ssh/id_rsa{,.pub}` or `~/.ssh/id_ed25519{,.pub}`, a GPG secret key + ownertrust
at `$GPG_SECRET_KEY_FILE` / `$GPG_OWNERTRUST_FILE`, and the `GITHUB_PAT` /
`GPG_PASSPHRASE` env vars — each used only if present (otherwise a fresh SSH key is
generated and GPG/PAT setup is skipped). The `GPG_*` defaults point at the owner's
dotfiles; set them to your own exported files (see the example below).

```bash
export GITHUB_PAT=<github-pat-with-write:packages>   # for `make login` / push to GHCR
```

## Quick start

### Build and run the images locally

```bash
make build-base && make run-base      # base image
make build-java && make run-java      # java dev image
make build-go   && make run-go        # go dev image
make build-dotnet && make run-dotnet  # dotnet dev image
```

`run-*` drops you into an interactive `bash` shell with the full toolchain on
`PATH` (`JAVA_HOME` / `GOROOT` set by the entrypoint; `DOTNET_ROOT` is an image
`ENV`, so it is also set under `docker exec`). `run-go` additionally
bind-mounts the host Docker socket (Docker-out-of-Docker) and the current directory,
and injects your SSH/GPG keys + PAT at container start (if present on the host).

### Go dev container with your SSH / GPG / GitHub credentials

The **go** image is credential-free; `make run-go` injects your credentials **at
container start** via read-only bind-mounts and env-by-name — no secret value ever
touches `docker`'s argv, and nothing is baked into the image. Provide whichever you
need; each is optional and used only if present:

```bash
# SSH key — auto-detected from ~/.ssh/id_rsa{,.pub} or ~/.ssh/id_ed25519{,.pub}
#   (read-only bind-mount; if absent, a fresh per-container key is generated)

# GitHub PAT — written to ~/.netrc inside the container for git-over-HTTPS auth.
#   Passed by env NAME only (the value never appears in argv).
export GITHUB_PAT=<github-pat-with-write:packages>

# GPG signing key — point these at YOUR exported secret key + ownertrust files
#   (read-only bind-mounts); the passphrase is passed by env NAME only.
gpg --export-secret-keys --armor KEYID > ~/gpg-secret.key
gpg --export-ownertrust                > ~/gpg-ownertrust.txt
export GPG_SECRET_KEY_FILE=~/gpg-secret.key
export GPG_OWNERTRUST_FILE=~/gpg-ownertrust.txt
export GPG_PASSPHRASE=<your-gpg-key-passphrase>

make build-go && make run-go                 # build (credential-free), then run with creds injected
```

Inside the container your SSH key is at `~/.ssh/`, your PAT is in `~/.netrc` (mode
`0600`), and your GPG key is imported into `~/.gnupg` — ready for `git clone` over
HTTPS and signed `git commit -S`.

> **Never** pass these as `docker build --build-arg` / values on the command line —
> that bakes the secret into the image history and exposes it via `ps` / `docker history`.
> The runtime-injection flow above is the only supported path.

### Run a published image (no build needed)

The `base`, `java` and `dotnet` images are published to GHCR — pull and run directly:

```bash
docker run -it --rm ghcr.io/andriykalashnykov/docker-ubuntu-base:26.04 bash
docker run -it --rm ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 bash
docker run -it --rm ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 bash
```

### Build a Java, Go or .NET app inside the container

Mount your project and run the toolchain. The entrypoint activates mise, so
`java`/`mvn`/`gradle`/`go`/`dotnet` and `JAVA_HOME`/`GOROOT`/`DOTNET_ROOT` are ready
(the tools resolve from any working directory, not only under `$HOME`):

```bash
# Java (image ships Java 25 LTS, Maven 3.9, Gradle 9)
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 mvn -B package
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 gradle build

# Go (image ships the pinned Go toolchain + dlv, goreleaser, swag, goose, …) — build go locally first
make build-go
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 go build ./...
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 go test ./...

# .NET (image ships the supported SDK lines; a bare `dotnet` uses the newest)
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 dotnet build
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-dotnet:26.04 dotnet test

# …or open an interactive shell with your project mounted and work normally:
docker run --rm -it -v "$PWD":/home/user/app -w /home/user/app \
  ghcr.io/andriykalashnykov/docker-ubuntu-java:26.04 bash
```

> The **go** image is built and smoke-tested in CI but never published; build it
> locally with `make build-go` before running it (it is local-only by policy; the
> image itself is credential-free and SSH/GPG/PAT are injected at run time).

### Select a .NET SDK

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
| `check-env` | Check that docker is installed |
| `login` | Log in to GHCR (uses GITHUB_PAT with write:packages) |
| `lint` | Lint Dockerfiles (hadolint) + script +x check + check-dotnet-support fixtures + image wiring (offline) |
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
| `check-image-wiring` | Fail if an image dir (*/.mise.toml) lacks its smoke-DIR target (in ci), CI smoke step or images paths-filter entry (part of lint) |
| `check-dotnet-support-test` | Offline fixture tests for check-dotnet-support (every pass/fail arm; part of lint) |
| `smoke-red` | RED-prove the smoke check on throwaway broken images (needs base + java + dotnet built) |
| `build-base-inline-cache` | Build remote cache for the base image |
| `build-base` | Build base image |
| `run-base` | Run base image |
| `push-base` | Push base image to a registry |
| `delete-base` | Delete base image locally |
| `build-java-inline-cache` | Build remote cache for the java dev image |
| `build-java` | Build java dev image |
| `run-java` | Run java dev image |
| `push-java` | Push java dev image to a registry |
| `delete-java` | Delete java dev image locally |
| `build-dotnet-inline-cache` | Build remote cache for the dotnet dev image |
| `build-dotnet` | Build dotnet dev image (supported .NET SDK lines, default = newest) |
| `run-dotnet` | Run dotnet dev image |
| `push-dotnet` | Push dotnet dev image to a registry |
| `delete-dotnet` | Delete dotnet dev image locally |
| `build-go` | Build go dev image (no secrets — image is credential-free) |
| `run-go` | Run go dev image (DooD socket + runtime-injected SSH/GPG/PAT creds) |
| `push-go` | Push go dev image (BLOCKED by default — local-only by policy; set ALLOW_GO_PUSH=1) |
| `delete-go` | Delete go dev image locally |
| `build-all` | Build base + go + java + dotnet images |
| `build-push-all` | Build and push the publishable images (base + java + dotnet; go is local-only) |
| `cleanup` | Cleanup docker images, containers, volumes, networks, build cache |

## Environment variables

| Variable | Purpose |
|----------|---------|
| `GITHUB_PAT` | GHCR auth (write:packages) for `login`/`push-*`; also injected into the **go** image `.netrc` at run time |
| `GPG_PASSPHRASE` | GPG key passphrase for the **go** image (passed to `make run-go` at run time) |
| `GPG_SECRET_KEY_FILE` | Path to your exported GPG **secret key** for the **go** image (`gpg --export-secret-keys`); default is the owner's dotfiles file |
| `GPG_OWNERTRUST_FILE` | Path to your exported GPG **ownertrust** for the **go** image (`gpg --export-ownertrust`); default is the owner's dotfiles file |
| `IMAGE_REGISTRY` | Override the publish registry (default `ghcr.io`) |

## CI/CD

- **`CI`** ([`main.yml`](./.github/workflows/main.yml)) — builds, smoke-tests,
  scans, signs and publishes the **base + java + dotnet** images to GHCR. Pipeline:
  `changes` (paths-filter, `dotnet/**` included; changes outside the image/config paths — docs,
  LICENSE, … — skip every image/config gate; the secret scan always runs) →
  `static-check` (`make lint`, which includes the offline `check-dotnet-support`
  fixture tests; Trivy filesystem vuln scan), `secrets` (Trivy
  secret scan of the whole tree, markdown included, on every push and PR) and
  `config-check` (`make actionlint` + `make renovate-validate`) → `build` (build
  base + java → offline smoke test → Trivy image scan → push on every non-PR event (`:26.04` +
  `:latest` + `:sha-…`) → cosign keyless signing by digest → SBOM generation (base) →
  dotnet: when its inputs changed, `make check-dotnet-support MODE=--pr` (a new GA line
  only warns; an index outage stops only dotnet/go, never the base/java publish) → build → smoke → Trivy image scan → push (every non-PR event) → cosign
  keyless signing (no SBOM, same as java) → build, smoke-test and secret-scan go)
  → `ci-pass` (single required status check). PRs build, smoke and scan but do not
  push/sign. The **go** image is built and smoke-tested in CI but never published
  (local-only by policy). dotnet and go run after the base/java publish, so a
  dotnet- or go-only failure cannot block it.
- **.NET support lines** ([`dotnet-support.yml`](./.github/workflows/dotnet-support.yml))
  — weekly cron + `workflow_dispatch`: `make check-dotnet-support` (strict). Red
  means a line must be added to or dropped from `dotnet/.mise.toml`.
- **Cleanup runs** ([`cleanup-runs.yml`](./.github/workflows/cleanup-runs.yml))
  — weekly prune of old workflow runs via the `gh` CLI.

Dependency updates are handled by **Renovate** (`renovate.json`): the Ubuntu base
tag (+ pinned digest), GitHub Action SHAs, the mise `ARG`, every mise-pinned tool,
the Makefile lint images (tag + digest) and the CI Trivy CLI (`TRIVY_CLI_VERSION`).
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
  --certificate-identity-regexp 'https://github.com/AndriyKalashnykov/docker-ubuntu/.github/workflows/main.yml@refs/.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## License

[MIT](./LICENSE)
