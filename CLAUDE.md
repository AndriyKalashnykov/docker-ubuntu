# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Docker Ubuntu base image plus Java, Go and .NET development-environment variants, built on
**Ubuntu 26.04 LTS**. Each image bundles a broad cloud-native / DevOps toolchain for use
as a disposable dev container. All CLI tool versions are pinned and managed by **mise**.
Images publish to **GHCR** (`ghcr.io/andriykalashnykov/...`).

## Build / Run Commands

All workflows go through the Makefile (`make help` lists every target):

```bash
make check-env        # Verify docker is installed
make lint             # pinned hadolint image over base/java/go/dotnet Dockerfiles (.hadolint.yaml) + script +x check + check-dotnet-support fixture tests + check-image-wiring (every `*/.mise.toml` dir has its `smoke-DIR` target in `ci`, a CI smoke step and an `images` paths-filter entry)
make actionlint       # pinned actionlint image over .github/workflows
make renovate-validate# pinned renovate image: validate renovate.json
make smoke-base|smoke-java|smoke-go|smoke-dotnet  # build the image, run every mise tool in it, assert its pinned version
make smoke-image IMG=... MANIFESTS="..."  # same check on an already-built image (no build; CI uses this)
make smoke-red        # RED-prove the smoke check on throwaway broken images (needs base+java+dotnet built)
make ci               # Local CI: lint + actionlint + renovate-validate + smoke-base/java/go/dotnet
make login            # Log in to GHCR (needs GITHUB_PAT with write:packages)
make build-base       # Build base; build-java/build-go/build-dotnet depend on this
make build-java       # Build Java dev image (FROM base)
make build-go         # Build Go dev image  (FROM base) — credential-free; creds injected at run time
make build-dotnet     # Build .NET dev image (FROM base) — supported SDK lines, default = newest
make check-dotnet-support [MODE=--pr]  # fail when pinned .NET majors differ from Microsoft's supported set (--pr: new GA line only warns)
make run-base|run-java|run-go|run-dotnet   # docker run -it --rm <img> bash (run-go bind-mounts the docker socket and CWD, joins the host docker group via --group-add — DooD)
make delete-base|delete-java|delete-go|delete-dotnet
make build-all        # build-base + build-go + build-java + build-dotnet
make build-push-all   # Build inline caches + images, push base + java + dotnet to GHCR (go is local-only)
make cleanup          # Remove all images/layers/exited containers/dangling vols + prune buildx
```

`make lint`/`make ci` are the local quality gates (there is no app source / test suite —
validation of an image is "does it build, and does every pinned tool run at its pinned
version" — `scripts/smoke-image.sh`). The smoke runs the container offline twice, from `/tmp`
(outside `$HOME`) and from the image WORKDIR (`$HOME`), and both must pass (`--network none`, `MISE_NOT_FOUND_AUTO_INSTALL=false`, so a missing tool cannot be
re-downloaded by its shim) and fails on a missing tool, a wrong version (whole-token
match: 1.37.3 does not match 1.37.30), a tool with no check line in
`scripts/smoke-in-image.sh` (a new mise tool must get one), fewer tools than the union
of the manifests' `[tools]` keys, a tool pinned in two manifests, an empty version, or a missing/garbled verdict. A tool pinned at several versions (the
dotnet SDK array) is checked once per version (`dotnet --list-sdks`), counts once per
version toward MIN_TOOLS, must list exactly the manifests' versions (a stale image
carrying a dropped line fails), and needs a `DEFAULT` check: `dotnet --version` must
equal the highest pin. When the manifests pin dotnet, an extra leg runs WITHOUT the
entrypoint (as `docker exec` / CI `container:` steps do) and builds + runs a console
app with EVERY pinned SDK (each pinned by a `global.json`, roll-forward disabled),
offline, requiring one `ok` verdict per SDK; it catches a missing image-level
`DOTNET_ROOT`, ICU, or an older SDK that is listed but cannot build. It needs Python 3.11+
(`tomllib`) on the host. `make smoke-red` proves each of those failure modes. Lint tools
run as pinned container images (`HADOLINT_VERSION`/`ACTIONLINT_VERSION`/`RENOVATE_VERSION`
in the Makefile, tag@digest, `--network none`), so local and CI use the same versions. `make delete-*` / `make cleanup` find images
by the `LABEL stage=<IMAGE_LABEL>` set in each Dockerfile, so the build-arg `IMAGE_LABEL`
is load-bearing for cleanup, not cosmetic. The registry is forced to `ghcr.io` with `:=`
(env-pollution-proof); override per-invocation with `make IMAGE_REGISTRY=...`.

## Tool / version management (read TOOLING.md)

**mise is the single tool-version manager.** Every CLI tool is pinned in a per-image
`.mise.toml` (`base/.mise.toml`, `java/.mise.toml`, `go/.mise.toml`, `dotnet/.mise.toml`); the base OS tag
(+ pinned digest) and mise itself are pinned via Dockerfile/Makefile `ARG`s/vars with
`# renovate:` annotations. **[TOOLING.md](./TOOLING.md)** is the authoritative strategy doc.
Key rules:

- A tool version lives in exactly one place (its `.mise.toml` line, or a `# renovate:`-
  annotated pin: a Dockerfile `ARG`, a Makefile `:=` var, or a workflow `env:` value).
  Never `latest`, never fetched-at-build-time (exceptions: Docker engine, below, and the
  dotnet-install script mise fetches for the pinned .NET SDKs — TLS only, no checksum).
- Validate a manifest before building: `cd <img> && mise ls --current` resolves every
  tool identifier; `mise install` in an isolated `MISE_DATA_DIR` proves versions install.
- mise configs MERGE: `base/.mise.toml` installs as the mise GLOBAL config
  (`~/.config/mise/config.toml`); java/go/dotnet add a GLOBAL fragment
  `~/.config/mise/conf.d/<img>.toml`, so each variant inherits the full base toolset.
  On a conflict the base `config.toml` WINS over `conf.d`, so a variant may only ADD
  tools; `scripts/smoke-image.sh` refuses a tool pinned in two manifests. Never a local `~/.mise.toml`: mise reads that only when the cwd is under
  `$HOME`, so `docker run -w /workspace` lost the variant's toolchain (the smoke runs
  from `/tmp` to catch it).
- `entry.sh` runs `mise activate --shims` + `mise env` at container start, so tool env
  (`JAVA_HOME`, `GOROOT`, …) is set in interactive AND non-interactive shells.
- .NET SDK lines: `dotnet/.mise.toml` pins `dotnet` as a TOML array, one entry per
  Microsoft-supported major (newest first); mise's core backend installs all into one
  `DOTNET_ROOT` (`~/.local/share/mise/dotnet-root`, also an image `ENV` so `docker exec`
  / CI container steps can run built apps); with no `global.json` the muxer picks the
  highest SDK. Policy: ship exactly the supported lines, drop one at EOL;
  `make check-dotnet-support` compares against Microsoft's `releases-index.json` and
  fails on a mismatch, two pins on one line, or a fetch failure / unknown support
  phase. `libicu78` is installed explicitly (only transitive in base; the soname tracks
  `UBUNTU_VERSION`). `DOTNET_CLI_TELEMETRY_OPTOUT=1`, `DOTNET_NOLOGO=1`. Renovate:
  per-line `# renovate:` regex manager, group `dotnet sdk`, majors disabled on purpose
  (see renovate.json).
- Backends in use: core (kubectl, helm, go, java, dotnet, …), `aqua:` (vivid, goreleaser),
  `github:` (s2i — not in the aqua registry; only `version_prefix`, no `exe`:
  mise ≥2026.10.14 fails installs on options a backend doesn't read, and
  `github:` never read `exe`; the archive's `s2i` lands on PATH by default),
  `go:` (Go dev CLIs).
  Non-mise tools stay off mise: apt packages (track the Ubuntu release) and
  docker-engine (UNPINNED — latest docker-ce from the `get.docker.com` script at
  build time; see TOOLING.md for why it is not pinned).

## Secrets (runtime injection, not baked into the image)

**All four images are credential-free at build time** — base, java, go and dotnet build
with no host secrets, so any of them can be built anywhere (including CI). base generates
its own SSH key; java and dotnet reuse the inherited one. The **go** image's operator credentials
(SSH/GPG/PAT) are injected **at container start** by `go/scripts/entry.sh`, from runtime
bind-mounts / env supplied by `make run-go` — they never enter the image filesystem:

| Credential | Runtime source (mounted/passed by `make run-go`) | In-container target | Absent → |
|-----------|--------|--------|----------|
| SSH key | `~/.ssh/id_rsa{,.pub}` → `/run/host-ssh/` (ro bind) | `~/.ssh/id_rsa{,.pub}` + `authorized_keys` | a fresh per-container key is generated |
| GPG key | `$GPG_SECRET_KEY_FILE` + `$GPG_OWNERTRUST_FILE` → `/run/host-gpg/` (ro bind) | imported into `~/.gnupg` | GPG import skipped |
| GPG passphrase | `$GPG_PASSPHRASE` (`-e`, value from env) | used for the import | GPG import skipped |
| GitHub PAT | `$GITHUB_PAT` (`-e`, value from env) | `~/.netrc` (0600) | `.netrc` not written |

The Makefile builds the `GO_RUN_CREDS` mount/env list conditionally (`$(wildcard ...)` +
`-e VAR` name-only, so secret VALUES never touch argv). Because the go image no longer
contains operator credentials it is now safe to build/share, but it stays **local-only by
policy** (a personal dev container, not part of the published base + java + dotnet set): CI builds and
smoke-tests go but never pushes it, **`make push-go` is blocked unless `ALLOW_GO_PUSH=1`**,
and `build-push-all` excludes it.

## Architecture

Four independent build contexts, one per image, layered by `FROM`:

```
ubuntu:26.04 (UBUNTU_VERSION)
  └─ base/   → docker-ubuntu-base   (apt dev tools, Docker-in-Docker, mise + base toolchain)
       ├─ java/ → docker-ubuntu-java (Java 25 LTS / Maven / Gradle via mise)
       ├─ go/   → docker-ubuntu-go   (Go toolchain & CLIs via mise, pinned in go/.mise.toml, kubebuilder, GPG, PostgreSQL)
       └─ dotnet/ → docker-ubuntu-dotnet (supported .NET SDK lines via mise, pinned in dotnet/.mise.toml, libicu78)
```

Each `<context>/` directory holds a `Dockerfile` and a pinned `.mise.toml`; base and go
also hold a small `scripts/` dir (java and dotnet use the `entry.sh` inherited from base).
`entry.sh` activates mise at container start; the **go** `entry.sh` also
runs `generate-ssh-keys.sh` / `generate-gpg-keys.sh` then, setting up credentials from
runtime bind-mounts (`/run/host-ssh`, `/run/host-gpg`) + env — nothing is baked into the
image. The old `install-*.sh` tool-fetch scripts were removed when mise took over.

### Cross-cutting build mechanics

- **Named USER (load-bearing)**: all four Dockerfiles use `USER $USER_NAME` (not numeric
  `1000:1000`). Numeric USER does NOT load supplementary groups, so passwordless `sudo`
  (group `sudo`) and docker-socket access (group `docker`) would silently break in the
  java/go/dotnet builds. Keep it as the name.
- **Base-image coupling**: `java/Dockerfile`, `go/Dockerfile` and `dotnet/Dockerfile` hardcode
  `FROM ghcr.io/andriykalashnykov/docker-ubuntu-base:$UBUNTU_VERSION`. The Makefile's
  `build-java`/`build-go`/`build-dotnet` depend on `build-base` to produce that tag locally; otherwise
  they pull the published base from GHCR.
- **Version pins**: only these live outside mise, each `# renovate:`-annotated:
  `UBUNTU_VERSION` (Makefile, passed `--build-arg`), `MISE_VERSION` (base Dockerfile
  `ARG`), the host-side lint images `HADOLINT_VERSION`/`ACTIONLINT_VERSION`/
  `RENOVATE_VERSION` (Makefile, tag@digest), and the CI Trivy CLI `TRIVY_CLI_VERSION`
  (`main.yml` `env:`). The lint tools are not in mise because the `.mise.toml` files are
  image manifests installed INTO the images. Java/Maven/Go/.NET and every other in-image tool
  version live in the `.mise.toml` files — do NOT add language version vars back to the
  Makefile.
- **Reproducible caching**: pinned tools make builds reproducible, so the old `random.org`
  cache-busting `ADD`s were removed; `build-*-inline-cache` targets push a `-cache` tag.

### CI

`.github/workflows/main.yml` (`name: CI`) builds, smoke-tests, scans, signs and
**publishes base + java + dotnet to GHCR**; go is built, smoke-tested and secret-scanned but never
pushed. Jobs: `changes` (dorny/paths-filter: `images` =
base/java/go/dotnet/scripts/Makefile/.hadolint.yaml/.trivyignore*/trivy.y*ml/trivy-secret.y*ml/main.yml,
`dotnet` = dotnet/**, scripts/check-dotnet-support.sh, Makefile, main.yml;
`config` = renovate.json/Makefile/workflows; changes outside these paths (docs, LICENSE,
…) skip every image/config gate; the secret scan always runs) → `static-check`
(`make lint`, incl. the offline check-dotnet-support fixture tests; Trivy fs vuln scan), `secrets` (Trivy fs secret scan of the whole tree,
all severities, NO path filter; `trivy.yaml` → `trivy-secret.yaml` disables Trivy's
builtin `markdown` allow rule so *.md files are scanned too) and `config-check`
(`make actionlint` + `make renovate-validate`) → `build` (build base+java → smoke →
Trivy image scans → GHCR login → push (every non-PR event: main pushes and tags) → cosign keyless signing by digest → SBOM
(base) → `make check-dotnet-support MODE=--pr` when `dotnet` changed (live index; a new GA
line only warns; placed here so an index outage stops only dotnet/go, never the base/java
publish) → build dotnet → smoke dotnet → Trivy scan dotnet → push dotnet (non-PR) →
cosign-sign dotnet (no SBOM, as java) → build go → smoke go → Trivy secret scan of go →
disk usage) → `ci-pass` aggregator (the single required check). dotnet and go run after
the base/java publish so a dotnet- or go-only failure turns the job red without blocking
that publish. `.github/workflows/dotnet-support.yml` runs `make check-dotnet-support`
(strict) weekly (cron) and on `workflow_dispatch`; red means a .NET line must be added
or dropped in `dotnet/.mise.toml`. The GHCR login comes after the
base/java scans so those scanners never run with registry credentials on disk; the job
token (packages: write, id-token: write) is still in-process for the whole job (see the
backlog). `trivy-secret.yaml` also holds the image-only false-positive allows (Maven's
stock settings.xml, Go stdlib test keys, the Go module cache, the ssl-cert snakeoil
key). Trivy's CLI is pinned by `TRIVY_CLI_VERSION` (Renovate, 7-day hold). No Docker
layer cache on purpose: apt and get.docker.com are unpinned, so a replayed layer would
ship stale packages behind a green scan. Push happens on every non-PR event (main pushes
and tags; PRs build+scan but don't push/sign). `cleanup-runs.yml` prunes old runs via `gh`. Renovate
(`renovate.json`) updates the Ubuntu tag (+ its pinned digest), Action SHAs, the mise
ARG, every mise-pinned tool, the Makefile lint images (tag + digest) and the CI Trivy
CLI (`TRIVY_CLI_VERSION`). java has its own Renovate group (`java temurin`), separate
from the `mise tools` group; the .NET SDK lines have theirs (`dotnet sdk`, 3-day hold,
majors disabled, tracked by the per-line `# renovate:` regex manager because the mise
manager reports dotnet as unsupported-datasource).

`platformAutomerge: false` is deliberate: main requires ci-pass; do not flip it. No
`vulnerabilityAlerts` block: Dependabot alerts are off by owner decision. GitHub secret
scanning + push protection are enabled on the repo.

## Skills

Use the following skills when working on related files:

| File(s) | Skill |
|---------|-------|
| `Makefile` | `/makefile` |
| `README.md` | `/readme` |
| `.github/workflows/*.{yml,yaml}` | `/ci-workflow` |
| `renovate.json` | `/renovate` |
| `base/Dockerfile`, `java/Dockerfile`, `go/Dockerfile`, `dotnet/Dockerfile` | `/harden-image-pipeline` |

When spawning subagents, always pass the conventions from the respective skill into the
agent's prompt.

## Improvement Backlog

- **Multi-arch (arm64)** — PREPARED but intentionally DISABLED; builds are `linux/amd64`
  only for now (see the commented scaffold near `build-base` in the Makefile). All
  asset-level blockers are cleared and a `linux/arm64` **base** build was confirmed to
  succeed (the hard part: full apt list + entire mise toolchain): gcloud (the one
  hardcoded `x86_64` asset) and cloud-sql-proxy were removed, the amd64-only `rar` package
  was swapped for `unrar` (arm64-available; extraction kept, proprietary creation dropped),
  and every mise-pinned tool has verified arm64 builds; `mise.run`, `get.docker.com`, and
  apt are already arch-aware. java/go/dotnet add only arch-clean layers but are not individually
  arm64-proven. To enable later: convert the build to `docker buildx --platform
  linux/amd64,linux/arm64 --push` (Makefile + CI) with multi-arch cosign/SBOM and a
  QEMU/native-arm-runner choice.
- **Publish go from CI** — now *unblocked* (the go image is credential-free; see "Secrets"
  above). Still local-only by policy; CI already builds, smoke-tests and secret-scans go,
  so enabling CI publish would only require adding go to the push/sign steps — no
  secret-surface decision remains.
- **Split publish into its own job** — the `build` job currently holds `packages: write`
  + `id-token: write` for every step, including the Trivy scans and the go build. Move
  push/sign/SBOM to a `publish` job (needs: build; images handed over by digest or
  artifact) that alone gets those permissions; `build` gets `contents: read`.
- **java + dotnet image SBOM** — `main.yml` generates `sbom-base.spdx.json` for the base
  image only; the **java** and **dotnet** images are published + cosign-signed identically
  but get **no SBOM**. Close the asymmetry by mirroring the `Generate SBOM (base)` step
  for both image refs. This
  is an image-hardening change — apply via `/ship-it harden`, not the default pipeline.
- **Scope `make delete-*` layer cleanup to this repo's own builds** — the `--filter
  label=$(IMAGE)` there filters on a label KEY that never exists, so the "remove image
  layers" step matches nothing. `label=stage=…` is NOT a safe fix: the label is
  inherited, so it would also force-delete untagged images a user built FROM base
  (measured). Record the built image id (`docker build --iidfile`) and remove only that.
- **Shell-form `ENTRYPOINT` in every image** (`bash -c "… $0 $@"`, DL3025-ignored)
  mangles complex multi-word `docker run … <cmd>` invocations (measured on base, java and
  dotnet: `docker run IMG bash -c '…'` fails with `-c: option requires an argument`);
  `make run-*` (bare `bash`) is unaffected. Latent ergonomics wart, not a bug.
- **.NET SDK library CVEs are not gated** — the dotnet Trivy image scan is `vuln-type: os`
  like base/java; a `--pkg-types library` scan found 61 `dotnet-core` targets under
  `dotnet-root` (incl. a fixable HIGH in a 10.0.405 SDK tool whose fix needs a newer SDK
  than Microsoft has shipped). Add an advisory library scan (`exit-code: '0'`, report
  uploaded); gating it would go red with nothing actionable.
- **Variant builds ignore `USER_NAME`/`USER_UID`/`USER_GID` overrides** — the Makefile
  forwards them to base only; java/go/dotnet then `USER user` against a base built with
  another name. Forward the `USER_*` build args in all three variant build targets.
- **Per-image registry** — the image list is hand-edited in ~8 homes (Makefile vars and
  smoke/build/push/delete targets, `build-all`/`build-push-all`/`cleanup`, `.PHONY`,
  `main.yml` build steps + paths filter, `smoke-red-test.sh`, the docs). Adding dotnet
  missed half of them on the first pass. Replace with `IMAGES := base java go dotnet` plus
  per-image manifest lists, CI calling `make smoke-<img>`.
- **`cleanup-runs.yml` prunes across all workflows**, not per workflow: a quiet weekly
  workflow (`dotnet-support.yml`) can lose its run history. Keep the newest N per workflow.
