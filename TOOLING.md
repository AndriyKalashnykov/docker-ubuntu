# Tooling & Version Management

This repo pins **every** tool it installs into the images, so builds are
reproducible and dependency bumps are automated. There is one rule:

> **A tool version lives in exactly one place, and that place is automatically
> tracked by Renovate.** Never `latest`, never fetched-at-build-time (exceptions:
> Docker engine; the dotnet-install script that mise uses for the pinned .NET SDKs;
> the `mise.run` installer script, unpinned, while `MISE_VERSION` is pinned; and
> `ssh-keyscan github.com`, checked against three pinned SHA256 fingerprints, where
> a mismatch fails the build — see below).

## Strategy at a glance

| Layer | Mechanism | Source of truth | Auto-updated by |
|-------|-----------|-----------------|-----------------|
| CLI dev tools (kubectl, helm, go, java, …) | **[mise](https://mise.jdx.dev)** | `base/.mise.toml`, `java/.mise.toml`, `go/.mise.toml`, `dotnet/.mise.toml` | Renovate `mise` manager |
| Go dev CLIs compiled at build time (dlv, goimports) | mise **`go:` backend** (the build deletes the Go module + build caches in the same RUN) | `go/.mise.toml` | Renovate |
| Prebuilt single binaries (goreleaser, vivid, revive, swag, goose) | mise **`aqua:` backend** | the `.mise.toml` files | Renovate (`github-tags` lookup, measured on Renovate 45.25.2) |
| s2i (not in the aqua registry) | mise **`github:` backend** (`version_prefix` only, no `exe`: mise ≥2026.10.14 fails installs on options a backend doesn't read, and `github:` never read `exe`) | `base/.mise.toml` | Renovate |
| .NET SDK lines (one per supported major) | mise core **`dotnet`** backend, a TOML array; all SDKs in one shared `DOTNET_ROOT` | `dotnet/.mise.toml` | Renovate regex custom manager (`# renovate: datasource=dotnet-version depName=dotnet-sdk` per line; group `dotnet sdk`, 3-day hold, majors disabled). New/EOL lines: manual, flagged by `make check-dotnet-support` |
| Base OS image | Docker `FROM` + `ARG UBUNTU_VERSION`/`ARG UBUNTU_DIGEST`, pulled from `mirror.gcr.io/library/ubuntu` (same digest; Docker Hub refused anonymous runner pulls on 2026-12-16) | `Makefile` (`UBUNTU_VERSION`) + Dockerfile `ARG` | Renovate (`# renovate:` custom manager on the ARG lines, not the FROM) |
| mise itself | `mise.run` installer script (fetched at build time, unpinned) installs the pinned `MISE_VERSION` | `base/Dockerfile` (`ARG MISE_VERSION`) | Renovate (`# renovate:`) |
| GitHub SSH host keys | `ssh-keyscan github.com` at build time, checked against three pinned SHA256 fingerprints; a mismatch fails the build | `base/Dockerfile` | — (manual, when GitHub rotates its keys) |
| OS packages (git, gnupg, postgresql-client…) | `apt-get` | the Dockerfiles | — (tracks the Ubuntu release) |
| Docker engine (docker-ce, containerd, plugins) | `get.docker.com` script, UNPINNED | `base/Dockerfile` | — (latest from download.docker.com at build time) |
| .NET SDK installer | mise's core dotnet backend fetches the current `dotnet-install` script from dot.net at build time; the SDK VERSIONS are pinned, but the script is not, and the SDK tarball is checked by TLS only (no checksum) | `dotnet/.mise.toml` (versions) | versions: Renovate; script: — |
| Lint tools (hadolint, actionlint, renovate validator) | pinned container images (tag@digest, run with `--network none` and `--pull never`), pulled from `ghcr.io` (hadolint, renovate) and `mirror.gcr.io` (actionlint), not Docker Hub, by `scripts/docker-pull-retry.sh`; not mise, because the `.mise.toml` files are image manifests installed INTO the images | `Makefile` (`*_VERSION`; the pulled ref is `*_IMAGE`) | Renovate (`# renovate:`, tag + digest; depName stays the Docker Hub name, the only registry Renovate reads release timestamps from) |
| Trivy CLI used in CI | trivy-action `version:` | `main.yml` (`TRIVY_CLI_VERSION`, passed to `build-images.yml` as an input) | Renovate (`customManagers:githubActionsVersions`, 7-day hold) |
| SBOM generator used in CI | BuildKit `--attest type=sbom,generator=`, pulled from `mirror.gcr.io` | `build-images.yml` job `env:` (`SBOM_GENERATOR`, tag@digest) | Renovate (workflow tag@digest regex manager, 7-day hold, no automerge) |

## Why mise for "everything possible"

Before this migration, every tool was fetched with a `curl …/releases/latest`
call at build time — no pins, no checksums, non-reproducible (two builds a day
apart could ship different tool versions). mise replaces all of that with a
declarative, pinned, lockable manifest.

mise manages a tool when a backend exists for it (core / `aqua:` / `github:` /
`go:` / asdf). The full active tool set is mise-managed; see the four `.mise.toml`
files for the authoritative list.

revive, swag and goose moved from `go:` (compiled from module source whose hashes
`go` checks against sum.golang.org) to `aqua:` prebuilt release binaries, which mise
verifies against the sha256 digest GitHub's release API reports for the asset
(`MISE_DEBUG=1 mise install` prints "using GitHub API digest for checksum
verification", measured on mise 2026.12.7). That is weaker provenance than a
compile, accepted for every published image: the published base already ships
prebuilt release binaries (`aqua:` vivid, `github:` s2i), as go does for goreleaser.

## What is NOT under mise (and why)

| Tool | Why it stays off mise | How it's still pinned |
|------|-----------------------|-----------------------|
| `git`, `gnupg`, `postgresql-client`, `podman`/`buildah`/`skopeo`, build tools | OS packages — belong to apt, not a version manager | Tracks the pinned Ubuntu release |
| Docker engine (CLI + `dockerd`; usable in `run-*` only with `DOCKER_SOCKET=1` or `DOCKER_NESTED=1`, see README "Containers inside a dev container (Docker and podman)") | Installed via the official `get.docker.com` convenience script in the base image | **Not pinned.** Each build takes the newest docker-ce from download.docker.com. The script's `VERSION` pin covers only docker-ce/cli/rootless-extras (containerd and the plugins still float) and matches by an unanchored grep, so a pin would be partial and could silently downgrade; CI builds without a layer cache, so every CI build gets current Docker |

## The image layering & mise config merge

```text
base/.mise.toml  → installed as the mise GLOBAL config (~/.config/mise/config.toml)
                   k8s + devops toolset every image inherits
   │
   ├─ java/.mise.toml → ~/.config/mise/conf.d/java.toml (GLOBAL fragment, adds tools) → + java/maven/gradle
   ├─ go/.mise.toml   → ~/.config/mise/conf.d/go.toml   (GLOBAL fragment, adds tools) → + go + go CLIs + kubebuilder + goreleaser
   └─ dotnet/.mise.toml → ~/.config/mise/conf.d/dotnet.toml (GLOBAL fragment, adds tools) → + .NET SDKs (supported lines)
```

The variant pins are a GLOBAL `conf.d` fragment, not a local `~/.mise.toml`: mise
reads a local config only when the working directory is under it, so with
`~/.mise.toml` a `docker run -w /workspace …` saw the base tools but no
java/go toolchain. The smoke check runs from `/tmp` so that layout fails it.
On a conflict the base `config.toml` wins over any `conf.d` fragment, so a variant
may only ADD tools, never re-pin a base one: the smoke refuses a tool pinned in two
manifests.

At container start, `base/scripts/entry.sh` runs `mise activate --shims` and
`mise env`, so every pinned
tool is on `PATH` with its environment (`JAVA_HOME`, `GOROOT`, …) set.
The dotnet image also sets `DOTNET_ROOT` as an image `ENV`, so `docker exec` and CI
`container:` steps (which skip the entrypoint) can run a built app's native launcher.

## How to add or bump a tool

1. **Bump a version** — edit the version string in the relevant `.mise.toml`
   (or the `ARG` for ubuntu/mise). Renovate will also open PRs for these
   automatically (.NET: within a major only).
2. **Add a new tool** — confirm a backend exists: `mise registry | grep <name>`
   (or use an explicit `aqua:owner/repo` / `go:module` ref). Prefer a prebuilt
   `aqua:` (or `github:`) release over `go:`, which compiles at build time; a tool
   with no short name may still be in the aqua registry (`aqua:pressly/goose`).
   Add the pinned line to the appropriate `.mise.toml` and its check line to
   `scripts/smoke-in-image.sh`, then rebuild the image.
3. **Add or drop a .NET SDK line** — edit the `dotnet` array in `dotnet/.mise.toml`
   (newest first, one entry per supported major, each with its `# renovate:`
   comment), then `make smoke-dotnet`. `make check-dotnet-support` (weekly in
   `dotnet-support.yml`) tells you when: it fails when the pinned majors differ from
   Microsoft's supported set, when two pins share a major, or when the release index
   cannot be read or a support phase is unknown.
4. **Validate before building** — `mise ls --current` from the build context
   directory confirms every tool identifier and version resolves.

## Validation

- `make renovate-validate` — validates `renovate.json` against the schema.
- `mise ls --current` (run inside `base/`, `java/`, `go/` or `dotnet/`) — confirms the
  manifest parses and all tool identifiers resolve.
- `make lint` — pinned hadolint image over every tracked Dockerfile, the
  committed-mode +x check on every tracked `*.sh`, the offline
  `check-dotnet-support` fixture tests, `check-env-test` (the `.env` loader and make's own guards),
  `check-image-wiring` (every `*/.mise.toml` image dir has its `smoke-DIR` target in
  `ci`, a smoke-image step in `build-images.yml`, an `images` paths-filter entry in
  `main.yml`, and, when a FROM uses an ARG without a non-empty default,
  `# check=skip=InvalidDefaultArgInFrom` in its Dockerfile's leading parser-directive
  block), `check-image-wiring-test` (its fixture corpus) and `check-smoke-dr` (every
  container `scripts/smoke-image.sh` starts or creates goes through its labelled `dr`
  wrapper) and `docker-pull-retry-test`. Needs Python 3.11+; the
  first run pulls the pinned hadolint image (`scripts/docker-pull-retry.sh`: up to 3
  attempts, no pull when the image is present), after that no network.
- `make actionlint` — pinned actionlint image over the workflows.
- `make smoke-base` / `smoke-java` / `smoke-go` / `smoke-dotnet` — build the image, then run every
  mise tool inside it, offline, from both `/tmp` and `$HOME`, and assert its
  pinned version (`scripts/smoke-image.sh`, needs Python 3.11+). A missing, wrong-version or
  unmapped tool fails, as does a tool count below the manifests' `[tools]` union.
  For dotnet it also checks every pinned SDK, that the image's SDK versions equal the
  manifest's exactly, that `dotnet --version` is the newest pin, and builds + runs a
  console app with every pinned SDK (each pinned by `global.json`) with the
  entrypoint bypassed (catches a missing `DOTNET_ROOT`, ICU, or an SDK that is listed
  but cannot build). `make smoke-image IMG=... MANIFESTS=...` runs the same check
  without building; `make smoke-red` proves each failure mode on throwaway broken images
  (local only; any skipped case exits 3 with `SMOKE-RED: PASS WITH SKIPS`, and on a box
  without trivy at `TRIVY_CLI_VERSION` run `ALLOW_SKIP=1 make smoke-red`).
- `make check-dotnet-support [MODE=--pr]` — pinned .NET lines vs Microsoft's
  supported set (needs network); `make check-dotnet-support-test` runs its offline
  fixture tests (part of `make lint`). Tunables (env, read by
  `scripts/check-dotnet-support.sh`):

  | Variable | Default | Purpose |
  |----------|---------|---------|
  | `RELEASES_INDEX` | the official .NET release-metadata `releases-index.json` URL | URL or file path of the release index |
  | `RELEASES_INDEX_RETRIES` | `3` | `curl --retry` |
  | `RELEASES_INDEX_TIMEOUT` | `30` | `curl --max-time` seconds |
  | `DOTNET_MANIFEST` | `dotnet/.mise.toml` | mise manifest to read |
