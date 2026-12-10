# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Docker Ubuntu base image plus Java, Go and .NET development-environment variants, built on
**Ubuntu 26.04 LTS**. Each image bundles a broad cloud-native / DevOps toolchain for use
as a disposable dev container. All CLI tool versions are pinned and managed by **mise**.
Images publish to **GHCR** (`ghcr.io/andriykalashnykov/...`).

## Build / Run Commands

All workflows go through the Makefile (`make help` lists every target):

```bash
make check-env        # Verify docker is installed; refuse secrets in .env/.env.example
make lint             # pinned hadolint image over base/java/go/dotnet Dockerfiles (.hadolint.yaml) + script +x check + check-env-test (RED-proves the .env controls) + check-dotnet-support fixture tests + check-image-wiring (every `*/.mise.toml` dir has its `smoke-DIR` target in `ci`, a CI smoke step and an `images` paths-filter entry)
make actionlint       # pinned actionlint image over .github/workflows
make renovate-validate# pinned renovate image: validate renovate.json
make smoke-base|smoke-java|smoke-go|smoke-dotnet  # build the image, run every mise tool in it, assert its pinned version
make smoke-image IMG=... MANIFESTS="..."  # same check on an already-built image (no build; CI uses this)
make smoke-red        # RED-prove the smoke check on throwaway broken images (needs base+java+dotnet built)
make ci               # Local CI: lint + actionlint + renovate-validate + smoke-base/java/go/dotnet
make login            # Log in to GHCR (needs GITHUB_PAT with write:packages, shell env)
make build-base       # Build base; build-java/build-go/build-dotnet depend on this
make build-java       # Build Java dev image (FROM base)
make build-go         # Build Go dev image  (FROM base)
make build-dotnet     # Build .NET dev image (FROM base) — supported SDK lines, default = newest
make check-dotnet-support [MODE=--pr]  # fail when pinned .NET majors differ from Microsoft's supported set (--pr: new GA line only warns)
make run-base|run-java|run-go|run-dotnet   # docker run -it --rm <img> bash with your identity applied; TRUST_CONTAINER=1 also forwards host agents/keys/gh token (run-go: + docker socket and this checkout at ~/host_launchdir, --group-add docker GID — DooD); run-base/java/dotnet mount nothing
make delete-base|delete-java|delete-go|delete-dotnet
make build-all        # build-base + build-go + build-java + build-dotnet
make build-push-all   # Build inline caches + images, push base + java + dotnet (CI publishes; locally needs ALLOW_LOCAL_PUSH=1)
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
in the Makefile, tag@digest, `--network none`), so local and CI use the same versions. `make delete-*` / `make cleanup` remove images
by tag (`--filter=reference=`); the `--filter label=$(IMAGE)` layer step matches nothing
(see the backlog), so `IMAGE_LABEL` is currently not load-bearing for cleanup. The registry is forced to `ghcr.io` with `:=`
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

## Identity and credentials (runtime only, never in an image)

**No image carries an identity or a credential.** Every image's git identity is the
placeholder `user <user@test.com>`, every account is password-locked (`passwd -l`),
and no build arg carries anything personal (build args: `UBUNTU_VERSION`,
`IMAGE_LABEL`, `BASE_IMAGE`, `USER_UID`/`USER_GID`/`USER_NAME` only).
`scripts/check-public-image.sh` enforces it: run by every smoke, and with `--secrets`
(adds a Trivy secret scan of every layer, needs trivy) before every local push. It
fails on an email (dotless too, in Env/Labels) or token-shaped string or a
`*TOKEN/*PASSWORD/*SECRET`/identity variable (incl. `GOPRIVATE`/`GONOPROXY`/`GONOSUMDB`/
`GITHUB_USER`, quoted or not) with a value in history/Env/Labels; a non-placeholder
`git var` identity, or any non-placeholder user.name/email, signingkey/gpgsign/
insteadOf/credential config in any git scope as the image user OR root; credential
files in `/root` or any `/home/*` (`.netrc`, `.git-credentials`, git/gh/kube/aws
credentials, docker `config.json` with auths, `.npmrc` token, `.pypirc`, Maven/NuGet/
Gradle passwords, a `GOPRIVATE` in `~/.config/go/env`, gnupg private keys, anything
in `.ssh` but config/known_hosts/*.pub); an email, token shape or credential
assignment in the CONTENTS of small config files (homes to depth 4 minus toolchain/
cache trees and the shipped `scripts/`, `/etc/skel`, `/etc/profile.d`,
`/etc/environment`, `/etc/gitconfig`); an unlocked `/etc/shadow` account; or a bare
run whose commit is not unsigned-placeholder. Every check has a smoke-red case.

Identity and credentials are applied at container start by
`base/scripts/setup-credentials.sh` (a child of `entry.sh`, so no umask/var leak),
from inputs `make run-*` provides (one `run-image` define for every image):

| Input | How `run-*` passes it | Gate |
|-------|-----------------------|------|
| `GIT_USER_NAME`/`GIT_USER_EMAIL`/`GITHUB_USER`/`GOPRIVATE` | `-e VAR` by NAME (exported make vars; values never pasted into the recipe) | always; defaults from host `git config --global` / `gh config get` |
| `GITHUB_PAT` | 0644 file in a 0700 tmpfs dir → `/run/secrets/github_pat` (ro); git credential helper reads it on demand | if exported; else `gh auth token` only with `TRUST_CONTAINER=1` |
| `GPG_PASSPHRASE`, `USER_PWD`, `ROOT_PWD` | same file mechanism (`gpg_passphrase`, `user_password`, `root_password`) | if exported |
| host ssh-agent | `$SSH_AUTH_SOCK` → `/run/host-ssh-agent.sock` | `TRUST_CONTAINER=1` |
| `~/.ssh/id_{ed25519,ecdsa,rsa}[.pub]` | ro mounts at `/run/host-ssh/` (`$(wildcard)`-guarded), copied to tmpfs | `TRUST_CONTAINER=1` |
| host gpg-agent | extra socket → `/run/host-gpg-agent.sock` + exported public key of `GPG_SIGNING_KEY` | `TRUST_CONTAINER=1`; signing on only after a real test signature (`--pinentry-mode error` is refused on the extra socket, so the test may prompt on the host; 60 s timeout) |
| `GPG_SECRET_KEY_FILE`/`GPG_OWNERTRUST_FILE` | ro mounts at `/run/host-gpg/`; passphrase preset; test-sign with `--pinentry-mode error` | if set (the setting is the opt-in) |
| `SIGN_COMMITS=1` | literal `-e SIGN_COMMITS=1` (only for exactly `1`) | SSH-signs (`gpg.format=ssh`) with the throwaway key and prints its public key; only in the last arm of the signing chain (no forwarded agent, no key file) and only when SSH uses the throwaway key and the identity is real; idea-round chose SSH over a generated GPG key (no agent, no expiry; a GitHub *signing* key grants no repo access) |

Runtime state lives on the `/dev/shm/docker-ubuntu` tmpfs: `ssh/`, `gnupg/`
(`GNUPGHOME`, exported by `entry.sh` and `.bashrc` only once setup created it; NOT an
image ENV, which broke gpg under `-u 0`/`--entrypoint`), `gitconfig`. setup refuses a
`/dev/shm/docker-ubuntu` that is a symlink or not owned by the user (`--ipc=host`/
shared IPC) and then sets nothing up; and `~/.gitconfig` never includes the tmpfs
path directly: it includes `~/.gitconfig.d/runtime`, which setup deletes first and
writes (an include of the tmpfs gitconfig) only after that ownership check. A
directly included tmpfs path let a planted gitconfig run code (`core.fsmonitor`,
measured with a shared IPC namespace); the smoke's shared-/dev/shm leg proves it. Exception: a runtime
password's hash is written to `/etc/shadow` in the container layer. `TRUST_CONTAINER`
is off by default because forwarded agents let ANY container process use the keys
(measured: ssh-add -D emptied a host agent; the gpg extra socket decrypts). Secrets
come from the shell env only: make itself `$(error)`s when `GITHUB_PAT`,
`GPG_PASSPHRASE`, `USER_PWD`, `ROOT_PWD`, `GH_TOKEN` or `GITHUB_TOKEN` got its value
from a makefile/.env (`$(origin)` is `file`/`override`: every assignment form,
`define`, `private`, `$(eval)`, an include), and `check-env` greps `.env.example`
for them (target-specific and `define` forms included). `scripts/check-env-test.sh`
(in `make lint`) RED-proves both, the `.env` refusals below and `make help` with a
`.env` present. `make login` needs `GITHUB_PAT` (no gh fallback: that token
lacks write:packages and would replace a working GHCR credential).

The Makefile snapshots the runtime vars from the environment before `-include .env`
and restores them after (escaped through `_mk_esc`, so `$`/`#`/quotes survive; known
limits: `\#`, a newline or leading spaces in the caller's own env; an empty export
wins), then resolves `RUN_EXPORTS` into simple variables BEFORE
`export`: an exported recursive `$(shell …)` variable is re-expanded inside every
later `$(shell)` and recursed forever (measured hang).

**Publishing is CI-only.** `push-base|java|dotnet` and every `*-inline-cache` target
start with `check-local-push` (needs `ALLOW_LOCAL_PUSH=1` from the command line or
shell; a `.env` value is refused, as are `IMAGE_REGISTRY`/`REGISTRY_OWNER` there,
by `check-registry`), log in, and run `check-public-image.sh --secrets`
before `docker push`. go is local-only: `push-go` starts with `check-go-push`
(`ALLOW_GO_PUSH=1`) before it logs in.

## Profiles and the layer rule

`base/profile/` is the shared profile, `COPY --chown`'d into the image user's home:
`.bashrc` (Ubuntu skel + interactive-only additions: `mise activate`, kubectl
completion, vivid colors, one ssh-agent per container that never writes to a
forwarded host agent, then `~/.bashrc.d/*.sh`), `.bash_aliases` (GNU `ls` flags),
`.gitconfig` (placeholder identity, aliases, includes `~/.gitconfig.d/image` and the
runtime `/dev/shm/docker-ubuntu/gitconfig`), `.gitignore_global` (editor/OS junk
only), `.ssh/config`. A variant's `profile/` ADDS `.bashrc.d/<img>.sh` /
`.gitconfig.d/image` / tool config files; it must not replace `.bashrc`.

Each setting lives in exactly one layer: image `ENV` (anything `docker run IMG cmd`
needs: `GOTOOLCHAIN=local`, `GOBIN`+PATH, `DOTNET_ROOT`, `~/.dotnet/tools` on PATH;
never a path only the entrypoint creates), tool config files (gitconfig, `gradle.properties`), `.bashrc` after the
interactive `return` (humans only), runtime (`setup-credentials.sh`: per person, per
run, secrets), build (installs only). `scripts/smoke-image.sh` checks each layer: a
non-interactive shell prints nothing, `-ic`/`-lic` have `MISE_SHELL` (an image ENV
cannot fake it), umask 0022, quoting survives, `-u 0`/`-u 4242` still run the
command, gpg works as root and without the entrypoint, global excludes load but do not hide `vendor/github.com`, plus per-language
values (go env + a `go.work` build; gradle.properties; dotnet completion + PATH).
No `GOFLAGS`: `-mod=mod` breaks every go.work workspace.

A new image (rust, node, …) gets all of this by building `FROM` base; it adds only
its `.mise.toml`, Dockerfile (with the `DEV_*` guard), optional `profile/`, and its
Makefile/CI wiring (`check-image-wiring` fails until that is complete).

## Architecture

Four independent build contexts, one per image, layered by `FROM`:

```
ubuntu:26.04 (UBUNTU_VERSION)
  └─ base/   → docker-ubuntu-base   (apt dev tools, Docker-in-Docker, mise + base toolchain)
       ├─ java/ → docker-ubuntu-java (Java 25 LTS / Maven / Gradle via mise)
       ├─ go/   → docker-ubuntu-go   (Go toolchain & CLIs via mise, pinned in go/.mise.toml, kubebuilder, goreleaser, PostgreSQL)
       └─ dotnet/ → docker-ubuntu-dotnet (supported .NET SDK lines via mise, pinned in dotnet/.mise.toml, libicu78)
```

Each `<context>/` directory holds a `Dockerfile` and a pinned `.mise.toml`; base also
holds `scripts/` (`entry.sh`, `setup-credentials.sh`) and `profile/`, inherited by every
variant; java and dotnet add a small `profile/`. The ENTRYPOINT (exec form, declared
once in base) sources `/home/$DEV_USER/scripts/entry.sh` by absolute path and only
when running as `DEV_UID`, then `exec "$@"` unconditionally, so `-u 0` or an
arbitrary uid still runs the command.

### Cross-cutting build mechanics

- **Named USER (load-bearing)**: base uses `USER $USER_NAME`, the variants `USER
  $DEV_USER` (base records `ENV DEV_USER/DEV_UID/DEV_GID`; each variant's first `RUN`
  fails the build when they are empty, i.e. on an older or foreign base), never numeric
  `1000:1000`. Numeric USER does NOT load supplementary groups, so passwordless `sudo`
  (group `sudo`) and docker-socket access (group `docker`) would silently break in the
  java/go/dotnet builds. Keep it as the name.
- **Base-image coupling**: the variant Dockerfiles take `ARG BASE_IMAGE` with NO owner
  default (`FROM ${BASE_IMAGE}:${UBUNTU_VERSION}`); the Makefile and CI pass
  `<registry>/<REGISTRY_OWNER>/docker-ubuntu-base`, REGISTRY_OWNER derived from the
  `origin` remote (`check-registry` validates it), so a fork builds on its own base.
  `build-java`/`build-go`/`build-dotnet` depend on `build-base`. No Dockerfile carries a
  `# syntax=` line: with it, BuildKit resolved a FROM tag that existed both locally and
  remotely from the REGISTRY (measured), building a variant on the published base.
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

## Handoff (2026-12-10) — branch `feat/shared-profile`, pushed as a backup only, no PR yet

**What the branch does:** shared profile (`base/profile` + per-image `profile/`
drop-ins), runtime-only identity and credentials (`setup-credentials.sh`,
`TRUST_CONTAINER=1`, `SIGN_COMMITS=1`, runtime passwords), configurable
`USER_UID/GID/NAME`, per-language settings, CI-only publishing, and
`check-public-image.sh`. One local WIP commit holds all of it (committed so nothing
is lost; NOT reviewed as final). The branch is pushed to origin as a BACKUP only: no
PR, and CI does not run on branch pushes (only `main`, tags and PRs), so nothing ran
or published. Do not open the PR before steps 1-2 below.

**Verified (measured this session):**
- smoke-base/java/dotnet PASS on the tree before the last three edits below; the
  owner's own end-to-end `make run-go TRUST_CONTAINER=1` on udesk passed (identity,
  GOPRIVATE, forwarded ssh key, gpg "Good signature").
- `scripts/check-env-test.sh` 19/19 (its `help` case RED-proven); check-public-image
  PASS on all 4 images; smoke-red was 34/34 before the review-round cases were added.
- Shared-/dev/shm attack: old include form runs a planted command (`PWNED`), fixed
  form refuses it (`SAFE`) — measured with `--ipc=container:`.

**NOT yet verified (the very next step):** the last gate run (`sp-fix.log`) failed at
smoke-go on `sign-commits-no-key-printed`, caused by the first version of the
verified-include fix; that is fixed (include now written right after the ownership
check; signing re-measured `G`) but the full suite has not re-run since. Also never
run yet: the 16 new smoke-red cases (pi-env-goprivate, pi-env-quoted, pi-go-env-w,
pi-root-ident, pi-system-ident, pi-dotfile-token, pi-skel-email, s6-bashrc-leak,
s7-gnupghome-env, s8-shm-include) and the new smoke legs (BASH_ENV non-interactive,
gpg as root / without entrypoint, shared-/dev/shm).

**Next steps, in order (no step may be skipped):**
1. Re-run everything: `make smoke-base smoke-java smoke-dotnet smoke-go smoke-red lint
   actionlint renovate-validate check-env` (each rc read on its own line). Fix what is
   red; every smoke-red case must fail for its OWN reason.
2. Second implementation-round review of the final diff (`git diff origin/main`):
   adversary-docker (+ `harden-image-pipeline.md`), adversary-security-secrets,
   adversary-bash-git-cli (+ `makefile.md`, `ci-workflow.md`), docs reviewer
   (+ `readme.md`, `claude.md`). Round 1 findings were all applied; round 2 checks
   the fixes (check-env-test, check-public-image content scan, GNUPGHOME removal,
   verified include, `/dev/shm` ownership guard, Dockerfile modes + GitHub host-key
   fingerprints, cache dirs, go `--no-install-recommends`).
3. Squash the WIP commit into a conventional message (no attribution lines; verify
   author with `git log -1 --format="%an <%ae>"`), push, open the PR, watch CI
   (`ci-pass`), merge, verify the post-merge publish and that the published images
   pass `scripts/check-public-image.sh`.
4. Never run anything with the owner's credentials (TRUST_CONTAINER, host gpg/ssh)
   without asking; ask the owner to run credential end-to-end checks and paste output.

**Next feature (separate PR, idea round DONE — both REVISE; build the revised
design):** private package repositories for go/java/dotnet via `.env`. Owner
answers: servers = GitHub (repos + Packages), Nexus/Artifactory on udesk, a
self-hosted git server; reads need a token; public CA certs (no private-CA input).
Revised design from the two reviews:
- **Maven:** image symlink `~/.m2/settings.xml` → `$RT/maven/settings.xml` (dangling
  is harmless, measured); default = repository+pluginRepository in an active profile
  (keeps Central); `MAVEN_MIRROR_OF` (`external:*`/`central`) only on request;
  https only; XML-escape every value; refuse `${` (Maven interpolates it, measured).
  Not `MAVEN_ARGS`/`-gs` (missing file = hard fail; `-gs` drops the HTTP blocker).
- **Gradle:** `~/.gradle/init.d/` script that branches on `repositoriesMode`
  (settings repo in `beforeSettings`; `allprojects` only under PREFER_PROJECT), every
  file read guarded with `canRead()`, password read raw from `/run/secrets`; do not
  touch `pluginManagement`. Working prototype: the reviewer's `initC.gradle`
  (scratchpad, will be gone — re-derive and re-measure in all three modes).
- **NuGet:** NO symlink (breaks `dotnet restore` without the entrypoint, measured);
  use the additive `~/.nuget/NuGet/config/*.Config` or
  `ENV NUGET_COMMON_APPLICATION_DATA=$RT/nuget` (both measured to merge, nuget.org
  kept); `packageSourceMapping` with `NUGET_SOURCE_PACKAGE_PATTERNS`; refuse `%`.
- **Go / git hosts:** pass `GOPROXY`/`GONOSUMDB`/`GOINSECURE` by name; per-host
  credentials via a read-only git credential-store file (`GIT_CREDENTIALS_FILE`)
  behind a get-only helper, never one token for all hosts; `GOAUTH` for Go's own
  HTTPS (default `netrc`) is UNVERIFIED — measure before relying on it.
- **Secrets:** turn `SECRET_VARS` into a registry (var → `/run/secrets` file) and
  derive the check-env regex and the run-image mount loop from it (today 9 copies);
  new non-secret vars join `RUNTIME_VARS`/`RUN_EXPORTS`; reject URLs with userinfo or
  token query params; refuse `http://` when a credential is present (Maven sends
  Basic auth over http, measured); extend check-public-image to the new variables
  and files; smoke the CONFIGURED arm offline (fake secret, all three Gradle modes,
  NuGet source list) and the unconfigured arm without the entrypoint.
- Names (tool's own terms): `MAVEN_REPOSITORY_URL/ID/USERNAME`, `MAVEN_MIRROR_OF`,
  `GRADLE_*` reuse the Maven repo, `NUGET_SOURCE_URL/NAME/USERNAME/PACKAGE_PATTERNS`;
  one token per server (`GITHUB_PAT` for `*.pkg.github.com`, needs a classic PAT
  with `read:packages`).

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
- **Publish go from CI** — now *unblocked* (the go image is credential-free; see "Identity and
  credentials" above). Still local-only by policy; CI already builds, smoke-tests and secret-scans go,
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
- **.NET SDK library CVEs are not gated** — the dotnet Trivy image scan is `vuln-type: os`
  like base/java; a `--pkg-types library` scan found 61 `dotnet-core` targets under
  `dotnet-root` (incl. a fixable HIGH in a 10.0.405 SDK tool whose fix needs a newer SDK
  than Microsoft has shipped). Add an advisory library scan (`exit-code: '0'`, report
  uploaded); gating it would go red with nothing actionable.
- **Per-image registry** — the image list is hand-edited in ~8 homes (Makefile vars and
  smoke/build/push/delete targets, `build-all`/`build-push-all`/`cleanup`, `.PHONY`,
  `main.yml` build steps + paths filter, `smoke-red-test.sh`, the docs). Adding dotnet
  missed half of them on the first pass. Replace with `IMAGES := base java go dotnet` plus
  per-image manifest lists, CI calling `make smoke-<img>`.
- **Private runtime dir off `/dev/shm`** — the ownership guard + verified include
  make a shared IPC namespace safe-but-inert (nothing set up). A container-private
  `--tmpfs /run/docker-ubuntu:uid=,gid=,mode=0700` from `run-*` would make it work
  there too (UNVERIFIED; bare `docker run` would still need /dev/shm).
- **Stale `docker-ubuntu.*` secret dirs** after a SIGKILL/OOM of `make run-*` are not
  swept (0700, documented in README); a sweep of dirs owned by you whose container
  no longer exists would close it.
- **Old GHCR image versions** published before this work still carry
  `ROOT_PWD=Docker!`/`USER_PWD=user` in history and as live passwords (default
  values, not personal). List with `gh api /users/<owner>/packages/container/docker-ubuntu-base/versions`
  and delete or document them.
- **`gitleaks`/Trivy on an armored PGP private key** in the tree is UNVERIFIED;
  `.gitignore` now blocks `*.key`/`*ownertrust*.txt`.
- **`cleanup-runs.yml` prunes across all workflows**, not per workflow: a quiet weekly
  workflow (`dotnet-support.yml`) can lose its run history. Keep the newest N per workflow.
