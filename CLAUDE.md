# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Docker Ubuntu base image plus Java and Go development-environment variants, built on
**Ubuntu 26.04 LTS**. Each image bundles a broad cloud-native / DevOps toolchain for use
as a disposable dev container. All CLI tool versions are pinned and managed by **mise**.
Images publish to **GHCR** (`ghcr.io/andriykalashnykov/...`).

## Build / Run Commands

All workflows go through the Makefile (`make help` lists every target):

```bash
make check-env        # Verify docker is installed
make lint             # pinned hadolint image over base/java/go Dockerfiles (.hadolint.yaml) + script +x check
make actionlint       # pinned actionlint image over .github/workflows
make renovate-validate# pinned renovate image: validate renovate.json
make smoke-base|smoke-java|smoke-go  # build the image, run every mise tool in it, assert its pinned version
make smoke-image IMG=... MANIFESTS="..."  # same check on an already-built image (no build; CI uses this)
make smoke-red        # RED-prove the smoke check on throwaway broken images (needs base+java built)
make ci               # Local CI: lint + actionlint + renovate-validate + smoke-base/java/go
make login            # Log in to GHCR (needs GITHUB_PAT with write:packages)
make build-base       # Build base; build-java/build-go depend on this
make build-java       # Build Java dev image (FROM base)
make build-go         # Build Go dev image  (FROM base) — credential-free; creds injected at run time
make run-base|run-java|run-go   # docker run -it --rm <img> bash (run-go bind-mounts the docker socket and CWD, joins the host docker group via --group-add — DooD)
make delete-base|delete-java|delete-go
make build-all        # build-base + build-go + build-java
make build-push-all   # Build inline caches + images, push to GHCR
make cleanup          # Remove all images/layers/exited containers/dangling vols + prune buildx
```

`make lint`/`make ci` are the local quality gates (there is no app source / test suite —
validation of an image is "does it build, and does every pinned tool run at its pinned
version" — `scripts/smoke-image.sh`). The smoke runs the container offline twice, from `/tmp`
(outside `$HOME`) and from the image WORKDIR (`$HOME`), and both must pass (`--network none`, `MISE_NOT_FOUND_AUTO_INSTALL=false`, so a missing tool cannot be
re-downloaded by its shim) and fails on a missing tool, a wrong version (whole-token
match: 1.37.3 does not match 1.37.30), a tool with no check line in
`scripts/smoke-in-image.sh` (a new mise tool must get one), fewer tools than the union
of the manifests' `[tools]` keys, a tool pinned in two manifests, an empty version, or a missing/garbled verdict. It needs Python 3.11+
(`tomllib`) on the host. `make smoke-red` proves each of those failure modes. Lint tools
run as pinned container images (`HADOLINT_VERSION`/`ACTIONLINT_VERSION`/`RENOVATE_VERSION`
in the Makefile, tag@digest, `--network none`), so local and CI use the same versions. `make delete-*` / `make cleanup` find images
by the `LABEL stage=<IMAGE_LABEL>` set in each Dockerfile, so the build-arg `IMAGE_LABEL`
is load-bearing for cleanup, not cosmetic. The registry is forced to `ghcr.io` with `:=`
(env-pollution-proof); override per-invocation with `make IMAGE_REGISTRY=...`.

## Tool / version management (read TOOLING.md)

**mise is the single tool-version manager.** Every CLI tool is pinned in a per-image
`.mise.toml` (`base/.mise.toml`, `java/.mise.toml`, `go/.mise.toml`); the base OS tag
(+ pinned digest) and mise itself are pinned via Dockerfile/Makefile `ARG`s/vars with
`# renovate:` annotations. **[TOOLING.md](./TOOLING.md)** is the authoritative strategy doc.
Key rules:

- A tool version lives in exactly one place (its `.mise.toml` line, or a `# renovate:`-
  annotated pin: a Dockerfile `ARG`, a Makefile `:=` var, or a workflow `env:` value).
  Never `latest`, never fetched-at-build-time (sole exception: Docker engine, below).
- Validate a manifest before building: `cd <img> && mise ls --current` resolves every
  tool identifier; `mise install` in an isolated `MISE_DATA_DIR` proves versions install.
- mise configs MERGE: `base/.mise.toml` installs as the mise GLOBAL config
  (`~/.config/mise/config.toml`); java/go add a GLOBAL fragment
  `~/.config/mise/conf.d/<img>.toml`, so each variant inherits the full base toolset.
  On a conflict the base `config.toml` WINS over `conf.d`, so a variant may only ADD
  tools; `scripts/smoke-image.sh` refuses a tool pinned in two manifests. Never a local `~/.mise.toml`: mise reads that only when the cwd is under
  `$HOME`, so `docker run -w /workspace` lost the variant's toolchain (the smoke runs
  from `/tmp` to catch it).
- `entry.sh` runs `mise activate --shims` + `mise env` at container start, so tool env
  (`JAVA_HOME`, `GOROOT`, …) is set in interactive AND non-interactive shells.
- Backends in use: core (kubectl, helm, go, java, …), `aqua:` (vivid, goreleaser),
  `github:` (s2i — not in the aqua registry; only `version_prefix`, no `exe`:
  mise ≥2026.10.14 fails installs on options a backend doesn't read, and
  `github:` never read `exe`; the archive's `s2i` lands on PATH by default),
  `go:` (Go dev CLIs).
  Non-mise tools stay off mise: apt packages (track the Ubuntu release) and
  docker-engine (UNPINNED — latest docker-ce from the `get.docker.com` script at
  build time; see TOOLING.md for why it is not pinned).

## Secrets (runtime injection, not baked into the image)

**All three images are credential-free at build time** — base, java, and go build with
no host secrets, so any of them can be built anywhere (including CI). base generates its
own SSH key; java reuses the inherited one. The **go** image's operator credentials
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
policy** (a personal dev container layered on the published base+java): CI builds and
smoke-tests go but never pushes it, **`make push-go` is blocked unless `ALLOW_GO_PUSH=1`**,
and `build-push-all` excludes it.

## Architecture

Three independent build contexts, one per image, layered by `FROM`:

```
ubuntu:26.04 (UBUNTU_VERSION)
  └─ base/   → docker-ubuntu-base   (apt dev tools, Docker-in-Docker, mise + base toolchain)
       ├─ java/ → docker-ubuntu-java (Java 25 LTS / Maven / Gradle via mise)
       └─ go/   → docker-ubuntu-go   (Go toolchain & CLIs via mise, pinned in go/.mise.toml, kubebuilder, GPG, PostgreSQL)
```

Each `<context>/` directory holds: a `Dockerfile`, a pinned `.mise.toml`, and a small
`scripts/` dir. `entry.sh` activates mise at container start; the **go** `entry.sh` also
runs `generate-ssh-keys.sh` / `generate-gpg-keys.sh` then, setting up credentials from
runtime bind-mounts (`/run/host-ssh`, `/run/host-gpg`) + env — nothing is baked into the
image. The old `install-*.sh` tool-fetch scripts were removed when mise took over.

### Cross-cutting build mechanics

- **Named USER (load-bearing)**: all three Dockerfiles use `USER $USER_NAME` (not numeric
  `1000:1000`). Numeric USER does NOT load supplementary groups, so passwordless `sudo`
  (group `sudo`) and docker-socket access (group `docker`) would silently break in the
  java/go builds. Keep it as the name.
- **Base-image coupling**: `java/Dockerfile` and `go/Dockerfile` hardcode
  `FROM ghcr.io/andriykalashnykov/docker-ubuntu-base:$UBUNTU_VERSION`. The Makefile's
  `build-java`/`build-go` depend on `build-base` to produce that tag locally; otherwise
  they pull the published base from GHCR.
- **Version pins**: only these live outside mise, each `# renovate:`-annotated:
  `UBUNTU_VERSION` (Makefile, passed `--build-arg`), `MISE_VERSION` (base Dockerfile
  `ARG`), the host-side lint images `HADOLINT_VERSION`/`ACTIONLINT_VERSION`/
  `RENOVATE_VERSION` (Makefile, tag@digest), and the CI Trivy CLI `TRIVY_CLI_VERSION`
  (`main.yml` `env:`). The lint tools are not in mise because the `.mise.toml` files are
  image manifests installed INTO the images. Java/Maven/Go and every other in-image tool
  version live in the `.mise.toml` files — do NOT add language version vars back to the
  Makefile.
- **Reproducible caching**: pinned tools make builds reproducible, so the old `random.org`
  cache-busting `ADD`s were removed; `build-*-inline-cache` targets push a `-cache` tag.

### CI

`.github/workflows/main.yml` (`name: CI`) builds, smoke-tests, scans, signs and
**publishes base + java to GHCR**; go is built, smoke-tested and secret-scanned but never
pushed. Jobs: `changes` (dorny/paths-filter: `images` =
base/java/go/scripts/Makefile/.hadolint.yaml/.trivyignore*/trivy.y*ml/trivy-secret.y*ml/main.yml,
`config` = renovate.json/Makefile/workflows; changes outside these paths (docs, LICENSE,
…) skip every image/config gate; the secret scan always runs) → `static-check`
(`make lint` + Trivy fs vuln scan), `secrets` (Trivy fs secret scan of the whole tree,
all severities, NO path filter; `trivy.yaml` → `trivy-secret.yaml` disables Trivy's
builtin `markdown` allow rule so *.md files are scanned too) and `config-check`
(`make actionlint` + `make renovate-validate`) → `build` (build base+java → smoke →
Trivy image scans → GHCR login → push (every non-PR event: main pushes and tags) → cosign keyless signing by digest → SBOM
(base) → build go → smoke go → Trivy secret scan of go → disk usage) → `ci-pass`
aggregator (the single required check). go runs after the base/java publish so a go-only
failure turns the job red without blocking that publish. The GHCR login comes after the
base/java scans so those scanners never run with registry credentials on disk; the job
token (packages: write, id-token: write) is still in-process for the whole job (see the
backlog). `trivy-secret.yaml` also holds the image-only false-positive allows (Maven's
stock settings.xml, Go stdlib test keys, the Go module cache, the ssl-cert snakeoil
key). Trivy's CLI is pinned by `TRIVY_CLI_VERSION` (Renovate, 7-day hold). No Docker
layer cache on purpose: apt and get.docker.com are unpinned, so a replayed layer would
ship stale packages behind a green scan. Push happens on `push`/tag events only (PRs
build+scan but don't push/sign). `cleanup-runs.yml` prunes old runs via `gh`. Renovate
(`renovate.json`) updates the Ubuntu tag (+ its pinned digest), Action SHAs, the mise
ARG, every mise-pinned tool, the Makefile lint images (tag + digest) and the CI Trivy
CLI (`TRIVY_CLI_VERSION`). java has its own Renovate group (`java temurin`), separate
from the `mise tools` group.

`platformAutomerge: false` is deliberate: main requires ci-pass; do not flip it. No
`vulnerabilityAlerts` block: Dependabot alerts are off by owner decision. GitHub secret
scanning + push protection are enabled on the repo.

## Skills

| File(s) | Skill |
|---------|-------|
| `Makefile` | `/makefile` |
| `README.md` | `/readme` |
| `.github/workflows/*.{yml,yaml}` | `/ci-workflow` |
| `renovate.json` | `/renovate` |
| `base/Dockerfile`, `java/Dockerfile`, `go/Dockerfile` | `/harden-image-pipeline` |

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
  apt are already arch-aware. java/go add only arch-clean layers but are not individually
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
- **java image SBOM** — `main.yml` generates `sbom-base.spdx.json` for the base image only;
  the **java** image is published + cosign-signed identically but gets **no SBOM**. Close
  the asymmetry by mirroring the `Generate SBOM (base)` step for the java image ref. This
  is an image-hardening change — apply via `/ship-it harden`, not the default pipeline.
- **Scope `make delete-*` layer cleanup to this repo's own builds** — the `--filter
  label=$(IMAGE)` there filters on a label KEY that never exists, so the "remove image
  layers" step matches nothing. `label=stage=…` is NOT a safe fix: the label is
  inherited, so it would also force-delete untagged images a user built FROM base
  (measured). Record the built image id (`docker build --iidfile`) and remove only that.
- **go shell-form `ENTRYPOINT`** (`bash -c "… $0 $@"`, DL3025-ignored) mangles complex
  multi-word `docker run … <cmd>` invocations; `make run-go` (bare `bash`) is unaffected.
  Latent ergonomics wart, not a bug.
