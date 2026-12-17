# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Docker Ubuntu base image plus Java, Go and .NET development-environment variants, built on
**Ubuntu 26.04 LTS**. Each image bundles a broad cloud-native / DevOps toolchain for use
as a disposable dev container. All CLI tool versions are pinned and managed by **mise**.
Images publish to **GHCR** (`ghcr.io/andriykalashnykov/...`).

## Build / Run Commands

All workflows go through the Makefile (`make help` lists every target):

```bash
make check-env        # Verify docker is installed; .env/.env.example must parse as .env data and set no secret
make check-host-paths # (prerequisite of every run-*) refuse whitespace or * ? [ in a host path run-* mounts (WORKSPACE included)
make lint             # pinned hadolint image over base/java/go/dotnet Dockerfiles (.hadolint.yaml) + script +x check + check-env-test (RED-proves the .env loader and make's own guards) + check-dotnet-support fixture tests + check-image-wiring (every `*/.mise.toml` dir has its `smoke-DIR` target in `ci`, a smoke-image step in build-images.yml, an `images` paths-filter entry in main.yml, and, when a FROM uses an ARG without a non-empty default, `# check=skip=InvalidDefaultArgInFrom` in its Dockerfile's leading parser-directive block; a directive BuildKit would refuse fails too) + check-image-wiring-test (fixture corpus of the BuildKit directive grammar measured on v0.35.2, required-ness, file states and end-to-end cases; `scripts/check-image-wiring-test.sh --measure`, local only, re-derives the grammar table and the required-ness verdicts against the daemon after a BuildKit bump) + check-smoke-dr (every container smoke-image.sh starts or creates goes through its labelled `dr` wrapper; its header lists the forms it cannot see) + docker-pull-retry-test (stub-docker fixtures of the lint-image pull retry) + retry-test / docker-push-retry-test / install-tool-test (fixtures of scripts/retry.sh, the push and idempotent-publish wrappers, the Trivy/cosign installer) + check-net-retry (+ check-net-retry-test: every workflow step declares its network handling; see "Network retries" under CI) + check-apt-retry (every apt or get.docker.com RUN runs inside the apt-retry loop; its rules and the forms it cannot see: "apt-retry" under Cross-cutting build mechanics) + check-apt-retry-test (fixture tests incl. the real tree reverted)
make actionlint       # pinned actionlint image over .github/workflows
make renovate-validate# pinned renovate image: validate renovate.json
make smoke-base|smoke-java|smoke-go|smoke-dotnet  # build the image, run every mise tool in it, assert its pinned version
make smoke-image IMG=... MANIFESTS="..."  # same check on an already-built image (no build; CI uses this)
make smoke-red        # RED-prove the smoke check on throwaway broken images (needs base+java+dotnet built; local only: CI does not run it)
make apt-retry-test   # behaviour-test base/build/apt-retry.sh against a fake signed mirror (mid-publish index, .deb 404, never-heals incl. the last attempt's own exit status, healthy, deterministic error) under bash -o pipefail, bash -c and sh, in the image base/Dockerfile's FROM resolves to (local only: CI does not run it; needs docker --network host, python3, gpg, dpkg-deb)
make ci               # Local CI: lint + actionlint + renovate-validate + smoke-base/java/go/dotnet
make login            # Log in to GHCR (needs GITHUB_PAT with write:packages, shell env)
make build-base       # Build base; build-java/build-go/build-dotnet depend on this
make build-java       # Build Java dev image (FROM base)
make build-go         # Build Go dev image  (FROM base)
make build-dotnet     # Build .NET dev image (FROM base) — supported SDK lines, default = newest
make check-dotnet-support [MODE=--pr]  # fail when pinned .NET majors differ from Microsoft's supported set (--pr: new GA line only warns)
make run-base|run-java|run-go|run-dotnet   # docker run -it --rm <img> bash with your identity applied; TRUST_CONTAINER=1 also forwards host agents/keys/gh token; container opt-ins on every run-*: DOCKER_SOCKET=1 / PODMAN_SOCKET=1 / DOCKER_NESTED=1 / PODMAN_NESTED=1 (see "Containers inside run-*" below); `WORKSPACE=/abs/dir` (command line only) bind-mounts that project at the SAME path with `-w` there (see the "Identity and credentials" table); run-go mounts nothing else, sets no `--name`, and gets NO docker socket unless DOCKER_SOCKET=1; every run-* mounts the private --tmpfs /run/docker-ubuntu (uid/gid from the image); an image is ABSENT only when `docker image ls -q -- <ref>` exits 0 and prints nothing (a failed ls, e.g. the daemon down, is refused without a pull; an inspect failure is never read as absent: podman-docker fails `{{println .Id}}` with rc 125 on a present image, so the format uses `.ID`); an absent image is pulled once (`docker pull -- <ref>`, docker's output and error on stderr, before the secret dir exists), then inspected once and its RepoDigest printed; a present image is never re-pulled (`docker pull <ref>` updates it), and a present image whose inspect fails or answers a non-id is refused without a pull; a failed pull names `make build-<img>` and is cause-neutral (no "not published" guess); the upstream-namespace hint is offered only for `PUBLISHED_IMAGES` (all four); every refusal that needs nothing from the image (opt-in values/pairs, DOCKERD_WAIT_SECONDS, sockets/context/docker info/XDG_RUNTIME_DIR) runs before the inspect; smoke-image never pulls (it tests the local build)
make delete-base|delete-java|delete-go|delete-dotnet
make build-all        # build-base + build-go + build-java + build-dotnet
make build-push-all   # Build inline caches + images, push base + java + dotnet + go (CI publishes; locally needs ALLOW_LOCAL_PUSH=1)
make cleanup          # HOST-WIDE: this repo's images, then EVERY <none> image, exited container, non-default bridge network and dangling volume on the host + builder prune -af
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
(`tomllib`) on the host. `make smoke-red` (local only: CI does not run it) proves each of those failure modes.
Its `expect` treats an empty pattern part, or a `leg=` scope whose leg is absent or
empty, as a harness error, never a free match. Any SKIP makes the summary
`SMOKE-RED: PASS WITH SKIPS (…)` and exits 3 unless `ALLOW_SKIP=1`; the
`pi-trivy-secret` case skips unless trivy at `TRIVY_CLI_VERSION` is on PATH, so on a
box without it run `ALLOW_SKIP=1 make smoke-red` (still reported as PASS WITH SKIPS).
Besides the image and `pi-*` cases it has 16 shell-layer `s*` cases (s1–s16).
Lint tools
run as pinned container images (`HADOLINT_VERSION`/`ACTIONLINT_VERSION`/`RENOVATE_VERSION`
in the Makefile, tag@digest, `--network none`, `--pull never`), so local and CI use the same versions.
They are not pulled from Docker Hub (anonymous CI pulls there were refused on 2026-12-16):
`*_IMAGE` = `ghcr.io/hadolint/hadolint`, `mirror.gcr.io/rhysd/actionlint`,
`ghcr.io/renovatebot/renovate` at the same tag@digest, made local first by
`scripts/docker-pull-retry.sh` (on `scripts/retry.sh`: 3 attempts, waits 10/30 s,
300 s per attempt, `DOCKER_PULL_ATTEMPTS`/`DOCKER_PULL_WAITS`/
`DOCKER_PULL_ATTEMPT_TIMEOUT`; an error containing `not found`, `manifest unknown`,
`denied`, `unauthorized` or `toomanyrequests` is permanent: exit 3 at once (with
`--retry-rate-limit`, used only by publish-image.sh's GHCR reuse pull,
`toomanyrequests` is retried); no pull when present; fixtures `make
docker-pull-retry-test`, in lint). The `# renovate:` depNames stay the Docker Hub names: Renovate gets release
timestamps only from Docker Hub (measured), so a ghcr/mirror depName would leave every
`minimumReleaseAge`-held update pending for ever. mirror.gcr.io serves only tags it
has cached and answers an uncached one with 429. `make delete-*` / `make cleanup` remove images
by tag (`--filter=reference=`), looked up when the recipe runs (`_rmi_ref`/`_rmi_label`;
make itself makes no docker call at parse time, `make help` included; with the daemon
down, delete-* prints docker's error, removes nothing and exits 0); the
`--filter label=$(IMAGE)` layer step matches nothing (see BACKLOG.md), so `IMAGE_LABEL` is currently not load-bearing for cleanup. The registry is forced to `ghcr.io` with `:=`
(env-pollution-proof); `make -e` / `MAKEFLAGS=e` is refused; override per-invocation on
the command line only, `make IMAGE_REGISTRY=...` (a `.env` value is refused).
`MAKEFILES` is refused too (any value, or an `override MAKEFILES` from a loaded
file): it makes make read environment-named makefiles first. Residual: that code has
already run when the refusal fires, and a file that `undefine`s `MAKEFILES` is not
caught. Host requirements: bash ≥ 4 (`scripts/env-load.sh` checks it) and GNU make
4.3 or newer in practice; the Makefile itself refuses a `.env` on make < 4.2 (no
`.SHELLSTATUS`).

## Tool / version management (read TOOLING.md)

**mise is the single tool-version manager.** Every CLI tool is pinned in a per-image
`.mise.toml` (`base/.mise.toml`, `java/.mise.toml`, `go/.mise.toml`, `dotnet/.mise.toml`); the base OS tag
(+ pinned digest) and mise itself are pinned via Dockerfile/Makefile `ARG`s/vars with
`# renovate:` annotations. **[TOOLING.md](./TOOLING.md)** is the authoritative strategy doc.
Key rules:

- A tool version lives in exactly one place (its `.mise.toml` line, or a `# renovate:`-
  annotated pin: a Dockerfile `ARG`, a Makefile `:=` var, or a workflow `env:` value).
  Never `latest`, never fetched-at-build-time (exceptions: Docker engine, below; the
  dotnet-install script mise fetches for the pinned .NET SDKs — TLS only, no checksum;
  the `mise.run` installer script, unpinned, while `MISE_VERSION` is pinned; and
  `ssh-keyscan github.com`, checked against three pinned SHA256 fingerprints, a
  mismatch fails the build).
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
- Backends in use: core (kubectl, helm, go, java, dotnet, …), `aqua:` (vivid, goreleaser,
  revive, swag, goose: prebuilt release binaries, not compiled),
  `github:` (s2i — not in the aqua registry; only `version_prefix`, no `exe`:
  mise ≥2026.10.14 fails installs on options a backend doesn't read, and
  `github:` never read `exe`; the archive's `s2i` lands on PATH by default),
  `go:` (dlv, goimports: compiled at build time).
  Non-mise tools stay off mise: apt packages (track the Ubuntu release) and
  docker-engine (UNPINNED — latest docker-ce from the `get.docker.com` script at
  build time; see TOOLING.md for why it is not pinned).

## Identity and credentials (runtime only, never in an image)

**No image carries an identity or a credential.** Every image's git identity is the
placeholder `user <user@test.com>`, every account is password-locked (`passwd -l`),
and no build arg carries anything personal (build args: `UBUNTU_VERSION`,
`IMAGE_LABEL`, `BASE_IMAGE`, `USER_UID`/`USER_GID`/`USER_NAME` only).
`scripts/check-public-image.sh` enforces it: run by every smoke, and with `--secrets`
(adds a Trivy secret scan of every layer and the image config) before every local
push; `--secrets` refuses a trivy that is not the `TRIVY_CLI_VERSION` CI pins. It
fails on an email (dotless too, in Env/Labels) or token-shaped string (`gh[pousr]_`,
`github_pat_`, `glpat-`, `AKIA`, `npm_`, `pypi-`, `dckr_pat_`, `xox[baprs]-`, a PEM
or PGP private-key header) in history/Env/Labels; a variable whose name contains, in
any case, `TOKEN|PASSWORD|PASSWD|PASSPHRASE|PWD|SECRET|_KEY|APIKEY|AUTH|CREDENTIAL|_PAT`
or ends in a whole-word `_PASS` (`DB_PASS`, not `BYPASS`), any name in the Makefile's
`SECRET_VARS`, or an identity variable (`GITHUB_USER`/`GOPRIVATE`/`GONOPROXY`/
`GONOSUMDB`/`GIT_USER_*`), with a value, quoted or not. `SECRET_VARS` is parsed
read-only from `../Makefile`: the script exits 2 unless it reads exactly one
`SECRET_VARS` line, so it needs the repo checkout next to it. `PWD`/`OLDPWD` are
excluded by exact name (`NAME_EXCLUDE`), and `NAME_ALLOW` entries are
`FILE|NAME|reason` (`SSH_AUTH_SOCK` only in `/home/<user>/.bashrc`); every exclusion
is printed with its reason. Also: a non-placeholder `git var` identity, or any non-placeholder
user.name/email, signingkey/gpgsign/insteadOf/credential, `core.askpass` or
`http.*.extraheader`/`sslkey`/`cookiefile` config in any git scope as the image user
OR root, probed from `/tmp` and from a fresh repo under `$HOME` (so `includeIf` is
evaluated); credential files in `/root` or any `/home/*` (`.netrc`,
`.git-credentials`, git/gh/kube/aws credentials, docker `config.json` with auths,
containers `auth.json`, helm registry `config.json`, terraform
`credentials.tfrc.json`, `.vault-token`, cargo credentials, `.npmrc` token,
`.pypirc`, Maven/NuGet/Gradle passwords, a `GOPRIVATE` in `~/.config/go/env`, gnupg
private keys, anything in `.ssh` but config/known_hosts/*.pub) and `/etc/ssh` host
keys; an email, token shape or credential assignment in the CONTENTS of small config
files (`find -maxdepth 4` from `/root`, `/home`, `/etc/skel`, `/etc/profile.d` — at
most three levels below a home, e.g. `~/.config/go/env` — minus mise installs,
Maven/NuGet package caches, the .NET tool dir and the shipped `scripts/`; `~/.cache`
and `~/go/pkg` are scanned; plus `/etc/environment`, `/etc/gitconfig`; it prints how
many files it scanned in all, in `/root` + `/home` and in `/etc`, and fails when the
homes contribute fewer than `CONTENT_HOME_MIN=8`); a PEM or PGP private key in a
small text file under `/etc`, `/root` or `/home` (no exceptions, so an image that
pulls in `ssl-cert` fails on its snakeoil key; pruned, so left to the Trivy
`--secrets`/CI scan: the same mise/Maven/NuGet/.NET trees); content in a Go cache
(`go/pkg/mod` and `.cache/go-build` in `/root` and every `/home/*`, plus the image
user's `go env GOMODCACHE GOCACHE` when they differ, asked offline through the
entrypoint and without it (stdout only; each under `timeout` inside the container,
`PUBLIC_IMAGE_GOENV_TIMEOUT`, default 60 s; a timeout, a failure, a relative path or
go found in one mode only fails), must be absent or empty real directories; go-build may
keep only the README (≤ 4096 B, no key/token header) and trim.txt (one line of
digits) that `go clean -cache` writes back; a failed find is a failure, not an
empty cache; fails when fewer than 4 default paths were checked); an unlocked
`/etc/shadow` account; or a bare run whose commit is not unsigned-placeholder.
`make smoke-red` has a failing `pi-*` case (45, plus the `pi-healthy`,
`pi-env-pwd-ok`, `pi-gomod-empty-ok` and `pi-goenv-stderr-ok` pass controls) for 15 of
check-public-image.sh's 30 `bad` sites — every content check (the Go cache one by
`pi-gomod-pem`, `pi-gobuild-cache`, `pi-gobuild-marker` and `pi-goenv-cache`; a key
under `~/.cache`/`~/go/pkg` by `pi-cache-pem`), the Go cache path floor
(`pi-no-home`), the go env probe failing (`pi-goenv-hang`: a `go` that never exits,
3 s limit, and no container left behind) and go found in one mode only
(`pi-goenv-oneside`); the real Trivy `--secrets` case runs only
with the CI-pinned trivy on PATH (else it is a SKIP); the other probe-did-not-run guards
(including the homes floor), the Go cache read-error, go env relative-path and
entrypoint/bypass disagreement checks, the bare-run commit checks (COMMIT/IDENT/GPGSIGN), the
trivy-missing/unreadable-pin preconditions and the `SECRET_VARS` parse (exit 2) have
no case.

Identity and credentials are applied at container start by
`base/scripts/setup-credentials.sh` (a child of `entry.sh`, so no umask/var leak),
from inputs `make run-*` provides (one `run-image` define for every image):

| Input | How `run-*` passes it | Gate |
|-------|-----------------------|------|
| `GIT_USER_NAME`/`GIT_USER_EMAIL`/`GITHUB_USER` | `-e VAR` by NAME (exported make vars; values never pasted into the recipe) | each only when non-empty; defaults from host `git config --global` / `gh config get` |
| `GOPRIVATE` | `-e GOPRIVATE` by NAME | `run-go` only, when non-empty; default `github.com/$GITHUB_USER` |
| `GITHUB_PAT` | 0644 file in a 0700 tmpfs dir → `/run/secrets/github_pat` (ro); git credential helper reads it on demand | if exported; else `gh auth token` only with `TRUST_CONTAINER=1` |
| `GPG_PASSPHRASE`, `USER_PWD`, `ROOT_PWD` | same file mechanism (`gpg_passphrase`, `user_password`, `root_password`) | if exported |
| host ssh-agent | `$SSH_AUTH_SOCK` → `/run/host-ssh-agent.sock` | `TRUST_CONTAINER=1` |
| `~/.ssh/id_{ed25519,ecdsa,rsa}[.pub]` | ro mounts at `/run/host-ssh/` (`$(wildcard)`-guarded), copied to tmpfs | `TRUST_CONTAINER=1` |
| host gpg-agent | extra socket → `/run/host-gpg-agent.sock` + exported public key of `GPG_SIGNING_KEY` | `TRUST_CONTAINER=1`; signing on only after a real test signature (`--pinentry-mode error` is refused on the extra socket, so the test may prompt on the host; 60 s timeout) |
| runtime dir | `--tmpfs /run/docker-ubuntu:uid=<DEV_UID>,gid=<DEV_GID>,mode=0700,size=16m` (uid/gid/user and the image ID from ONE `docker image inspect -f '{{println .ID}}…'`, after a `docker image ls -q` that decides absent/present (and the pull, if absent); the ID is validated (`sha256:<64 hex>`, or bare hex as podman-docker answers `.ID`) and `docker run` starts that ID, so a re-tag in between cannot mismatch them) | always; without it (bare `docker run`, Docker's default 1777 tmpfs, another uid) setup applies the git identity only |
| `GPG_SECRET_KEY_FILE`/`GPG_OWNERTRUST_FILE` | ro mounts at `/run/host-gpg/`; passphrase preset; test-sign with `--pinentry-mode error` | if set (the setting is the opt-in) |
| `WORKSPACE` (project) | `--mount type=bind,src=<realpath>,dst=<realpath>` + `-w <realpath>` (same path, so a host-path bind mount made from inside through `DOCKER_SOCKET`, e.g. Testcontainers, resolves on the host); `_shq`-quoted; done once in `run-image` | only when its value came from an assignment on THIS make's own argv (`_WS_ORIGIN`: `$(origin)` `command line` AND, in `/proc/$PPID/cmdline` read NUL-safe in a `$(shell)`, skipping argv[0] and every option argument (the word after a short cluster ending in `C f I o W E`, or after any prefix, ambiguous ones included, of one of the long options listed in the Makefile (`--sync-mutex` is not among them), without `=`; none after `--`), the LAST whole word `WORKSPACE` [blanks] `=`/`:=`/`::=`/`:::=` (never `+=`/`?=`/`!=`) whose value, leading blanks stripped, is byte-equal to make's effective value (both sides compared with `\` doubled and newline as `\n`: make drops a raw newline from a `$(shell)` command); the shell prints only ok/makeflags/unverifiable, never an argument; no `/proc` (not Linux) = ignored with a warning; a value from the environment, e.g. Jenkins', or from MAKEFLAGS (environment or parent make, any assignment form) is ignored with its own warning; a parent make passing `WORKSPACE=…` on the sub-make's argv is honoured); the resolved path is re-checked just before `docker run` and a change is refused: this NARROWS the symlink-swap window, it does not close it (docker mounts the checked `$wsr`, resolved again by the daemon at mount time); refused before the image inspect: not absolute (zsh leaves `~` after `=`), `,` or `"`, not an existing directory after `realpath -e` (or resolving to whitespace/glob/`,`/`"`), equal to the resolved `$HOME`, a parent of it, outside it (owner policy for now), a hidden first component under it (`~/.ssh`, `~/.config`, …: derived); after it: equal to, a parent or a child of `/home/<DEV_USER>` (names `make build-<img> USER_NAME=`); warnings, never refusals: the grant (the container can write `.git/hooks`/`.git/config`: code runs as you on the host), a directory owner other than DEV_UID (names `make build-<img> USER_UID=$(id -u) USER_GID=$(id -g)`), a rootless/userns engine (`docker info` SecurityOptions; looks root-owned inside) |
| container opt-ins | `DOCKER_SOCKET`/`PODMAN_SOCKET`/`DOCKER_NESTED`/`PODMAN_NESTED` (+ `*_SOCKET_PATH`, `DOCKERD_WAIT_SECONDS`): see "Containers inside run-*" below | each only for exactly `1`; shell/command line only |
| `SIGN_COMMITS=1` | literal `-e SIGN_COMMITS=1` (only for exactly `1`) | SSH-signs (`gpg.format=ssh`) with the throwaway key and prints its public key; only in the last arm of the signing chain (no forwarded agent, no key file) and only when SSH uses the throwaway key and the identity is real; idea-round chose SSH over a generated GPG key (no agent, no expiry; a GitHub *signing* key grants no repo access) |

**Containers inside run-\*** (user-facing table and grants: README "Containers
inside a dev container (Docker and podman)"; socket paths and troubleshooting:
docs/containers.md, which `OPTIN_SEE` names). docker/dockerd,
podman, buildah and skopeo are installed in every image but run nothing without an
opt-in. Four opt-ins in the one `run-image` define (`OPTIN_VARS`), so every image,
present and future, gets them: each is on only for exactly `1` (`_opt_on`, decided at
make time); empty/`0` is off; any other value is refused by the RECIPE, never a
parse-time `$(error)` (help/lint keep working with junk exported). All seven vars
(`DOCKER_SOCKET`, `DOCKER_SOCKET_PATH`, `DOCKER_NESTED`, `PODMAN_SOCKET`,
`PODMAN_SOCKET_PATH`, `PODMAN_NESTED`, `DOCKERD_WAIT_SECONDS`) are in
`SHELL_ONLY_VARS` (refused in `.env`). What each grants (every home must say it:
the warnings, README, `.env.example`, the help header): `DOCKER_SOCKET`,
`DOCKER_NESTED` and `PODMAN_NESTED` are ROOT ON THE HOST (for `PODMAN_NESTED`
measured: with its flags `sudo` can write the host-global
`/proc/sys/kernel/core_pattern`; not with default flags, nor without
`systempaths=unconfined`), `PODMAN_SOCKET` is the host account (it can mount your
home, and so root the next time you use sudo or docker); never describe one as
"less than `--privileged`".
`DOCKER_SOCKET`: the current `docker context`'s `unix://` socket (recipe time;
non-unix refused) or `DOCKER_SOCKET_PATH` → `/var/run/docker.sock`, `--group-add`
its gid. `PODMAN_SOCKET`: `$XDG_RUNTIME_DIR/podman/podman.sock` (empty
`XDG_RUNTIME_DIR` refused) or `PODMAN_SOCKET_PATH` → `/run/podman/podman.sock` +
`CONTAINER_HOST` (podman runs `--remote`; no `DOCKER_HOST`). Both: absolute, no `:`
or `,`, `[ -S ]`, gid by `stat -L` assigned and checked BEFORE `docker run` (a
failed substitution inside the run's argv does not trip `set -e`), a rootless or
userns-remapped outer engine refused (`docker info` SecurityOptions; its exit status
is tested, so a daemon that is down (docker 29: `[]`, rc 1) or a podman-docker shim
(rc 125) is refused, never read as "not rootless"), whitespace/glob refused by
`check-host-paths` while the opt-in is on. `DOCKER_NESTED`: `--privileged
--init -v /var/lib/docker -e DOCKER_NESTED=1`; `entry.sh` runs
`scripts/start-dockerd.sh` (sudo: moby hack/dind cgroup-v2 prep, bounded retry, its
errors silenced as a group; dockerd logs to `/var/log/dockerd-nested.log`; waits
`DOCKERD_WAIT_SECONDS` (0-9999, no leading zero, else reported and 20; run-* refuses
a bad value and forwards a good one by value, and warns that it is ignored when
`DOCKER_NESTED` is not 1; 0 = no wait, one "starting in the background" line), each
probe `timeout 3 docker info`, and stops at once when the dockerd PID is gone or a
zombie; one stderr line either way; never fatal, never stdout). `PODMAN_NESTED`: `--cap-add
SYS_ADMIN` + apparmor/seccomp/systempaths unconfined (measured: dropping any one
fails) + `--device /dev/net/tun` + an anonymous volume at
`~/.local/share/containers` (base pre-creates it user-owned so the volume inherits
that; root-owned fails) and `base/profile/.config/containers/containers.conf`
(slirp4netns; passt is not installed); under `DOCKER_NESTED` only the volume is
added. `DOCKER_SOCKET` + `DOCKER_NESTED` is refused (both own the socket), and
`PODMAN_SOCKET` + `PODMAN_NESTED` (`CONTAINER_HOST` makes podman `--remote`, so the
nested one would silently run on the host). The nested opt-ins need the image's
support: base sets `ENV DEV_NESTED_OPTINS=1`, and run-* refuses them on an image
whose Env (same single inspect) lacks it: the error names `make build-<img>` and `docker pull -- <ref>` (only the build when run-* has just pulled it). Each active opt-in prints
one stderr warning ending in what it grants, keyed on the same `_opt_on` that adds
the flags, and the "NOT forwarded" notice (TRUST_CONTAINER off) appends `, but
<OPT>=1 can read them from the host` for every active opt-in (`_OPT_ON_LIST`). No
opt-in, no flag: run-go lost its unconditional DooD socket. The smoke's nested legs
feed `scripts/smoke-nested-in-image.sh` into the container (`bash -s docker|podman`;
kept out of smoke-image.sh because its container starts happen inside the dev
container, not on the host `check-smoke-dr` guards): the nested dockerd builds a
`FROM scratch` image from the image's static `yq` and runs it; podman runs it with
`--rootfs`; each must print exactly the outer `yq --version`.

Runtime state lives at the fixed path `RT=/run/docker-ubuntu`, a tmpfs that
`make run-*` mounts, private to this container unless you share it: a shared tmpfs
volume, `--pid=container:` (same uid) and `--volumes-from` (which also carries
`/run/secrets/*`) all expose it; each needs docker access, which is root on the host
anyway. It holds `ssh/`, `gnupg/`, `gitconfig`. Nothing is written to
`/dev/shm`, so `--ipc=host` or a shared IPC namespace changes nothing. setup first
deletes `~/.gitconfig.d/runtime` and `~/.gitconfig.d/identity`, then applies ONE gate:
`RT` is not a symlink, is a mountpoint, is a tmpfs, is owned by the image user and is
mode 700 (`ssh/` and `gnupg/` re-verified: real dirs, ours). On failure (bare run,
Docker's default 1777 `--tmpfs`, another uid) it writes only `GIT_USER_NAME`/
`GIT_USER_EMAIL` to `~/.gitconfig.d/identity` (owner decision: identity only, no
secrets) and prints the exact `--tmpfs` flag, but only when an input was offered and
dropped (a secret file, a mounted key, a forwarded agent socket, `SIGN_COMMITS=1` or
`GPG_SIGNING_KEY`): a plain bare `docker run IMG cmd` is silent on stderr. The gate's
mountpoint and tmpfs-type arms each have a refuse leg (a dir baked into an image
layer; a named local volume on the docker data-root filesystem, e.g. ext4). With the gate passed, identity and
everything else go into `RT/gitconfig`, and `~/.gitconfig.d/runtime` (an include of
it) is written only then. `.gitconfig` includes `~/.gitconfig.d/image`, `identity`,
`runtime`, in that order. Readers use the static `RT` paths with ownership checks:
`GNUPGHOME` is exported by `entry.sh` and `.bashrc` only when `RT` and `RT/gnupg` are
ours and not symlinks (NOT an image ENV, which broke gpg under `-u 0`/`--entrypoint`);
`.bashrc` `ssh-add`s only key files we own; `.ssh/config` names static `IdentityFile
/run/docker-ubuntu/ssh/id_*`. The GPG arms set `gpg.program` to
`~/scripts/gpg-rt` (gpg pinned to `RT/gnupg`), so `docker exec … bash -c 'git commit'`
(IDEs, scripts) signs too; called by another uid (e.g. `docker exec -u 0`), gpg-rt
says to run git as the image user. The throwaway SSH key is regenerated on every
setup run (a restart means a new key). Smoke legs: gpg-exec-sign,
ssh-exec-sign-rerun-restart, bare-identity-only, bare-noinput-silent,
refuse-tmpfs-foreign-uid/default-1777, refuse-rt-volume, refuse-rt-layer-dir,
ipc-peers, volumes-from-home, docker-nested, docker-nested-unprivileged,
docker-nested-nowait, podman-nested, workspace-same-path. Exception: a runtime password's hash is
written to `/etc/shadow` in the container layer. `TRUST_CONTAINER`
is off by default because forwarded agents let ANY container process use the keys
(measured: ssh-add -D emptied a host agent; the gpg extra socket decrypts).

Secrets come from the shell env only: make itself `$(error)`s when a `SECRET_VARS`
value (`GITHUB_PAT`, `GPG_PASSPHRASE`, `USER_PWD`, `ROOT_PWD`, `GH_TOKEN`,
`GITHUB_TOKEN`) has `$(origin)` `file`, `override` or `command line`. `.env` is never
included as make code: `scripts/env-load.sh` validates every line against `ENV_SPEC`
(`KEY:class`) and prints nothing unless the whole file is valid. Grammar: `KEY=VALUE`,
`KEY="…"`, `KEY='…'`, blank lines, `#` comments; refused: an `export` prefix, spaces
around `=`, a duplicate key, control characters, NUL, a BOM. Value classes: `uint`,
`user`, `login`, `one`, `goprivate`, `text`. Refusal classes: `secret` (`SECRET_VARS`),
`shell` (`TRUST_CONTAINER`, `GPG_SECRET_KEY_FILE`, `GPG_OWNERTRUST_FILE`, the seven
container opt-in vars, `WORKSPACE`, `ALLOW_LOCAL_PUSH`), `cmdline` (`IMAGE_REGISTRY`, `REGISTRY_OWNER`);
any other key is refused. `check-env` runs the loader over `.env.example` and `.env`
(the repo's own, not the caller's cwd) and greps both for secrets with a pattern
derived from `SECRET_VARS`. Every `run-*` first runs `check-host-paths`: it refuses a
space, tab, newline, `*`, `?` or `[` in `GPG_SECRET_KEY_FILE` and
`GPG_OWNERTRUST_FILE` always, and in `SSH_AUTH_SOCK`, `HOST_GPG_AGENT_SOCK` and
`HOME` only with `TRUST_CONTAINER=1` (make's `$(wildcard)` would skip the mount or pass
the pattern unexpanded), in `DOCKER_SOCKET_PATH`/`PODMAN_SOCKET_PATH` only while
that opt-in is on, and in `WORKSPACE` only while it is active (command line), printing
the variable names only. `scripts/check-env-test.sh` (in
`make lint`, 298 cases) RED-proves the loader, that `OPTIN_SEE` names an existing
heading, make's guards (incl. `MAKEFILES`, `check-host-paths`, the derived grep),
precedence, `make help` with a `.env` present, `run-*` starting the container by image
ID (`sha256:` and bare hex), the pull of an absent image (argv, call order `image ls`,
pull, `image inspect`, run; one inspect; failure messages; pull before the secret dir;
pull progress off stdout; no pull in any present-image case, on a podman-docker that
rejects `.Id`, when ls fails, or before a pre-image refusal), zero docker calls at
parse time, every container opt-in on every `run-*` (exact flags + warning and what it
grants, refusals incl. both refused pairs, an image without the nested marker,
`docker info` failing, `DOCKERD_WAIT_SECONDS`, the "NOT forwarded" notice naming the opt-ins,
real AF_UNIX socket fixtures), `WORKSPACE` on every `run-*` (the exact `--mount`/`-w`
pair through a symlink, every refusal with its message, `.env` and environment
values, the grant/uid/rootless warnings, a hostile directory name as one literal
argument, a fixture `HOME`), run-go with no mount and no `--name`, `REGISTRY_OWNER`
under `make -f` from another owner's repo, `delete-*` with the image present and absent, hostile
`REGISTRY_OWNER`, `IMAGE_NAME` and `GITHUB_USER` values staying data, command-line values staying raw and exported (no parse-time `$(shell)`, a `$` kept), environment values staying raw (`$(shell touch pwned)` runs nowhere): `IMG`/`MANIFESTS`/`MODE`/`ALLOW_*` through `help`, `MANIFESTS` through `make -n smoke-image`, `MODE` through `make -n check-dotnet-support`, `SSH_AUTH_SOCK` and `HOME` through `help` with `TRUST_CONTAINER=1`; `WORKSPACE` in MAKEFLAGS ignored in every assignment form, and also when argv holds a `WORKSPACE=` word that is an option argument (`-I`, `-sI`, `--include`, `-o`, `-W`) or `?=`, or sits after a newline inside another argument; an argv value holding a backslash, `\n` text and a newline still compared equal (and then refused by the path check); argv beating a hostile MAKEFLAGS; the option-argument skip alone (MAKEFLAGS and the `-I` word carrying the same value) and the equality alone (`WORKSPACE=` then `WORKSPACE+=x`) each ignoring it; the last of two words winning; a leading blank in the value stripped, honoured on a sub-make's argv, a symlink swapped during the inspect refused, `MAKEFILES=` on the command line refused, (one literal word
through smoke-base, smoke-image, build-base, delete and smoke-red too), and the
newline refusal.
`make login` needs `GITHUB_PAT` (no gh fallback: that token lacks write:packages and
would replace a working GHCR credential).

Precedence: command line > shell env (an empty export counts) > `.env` > default. A
`.env` value is assigned only when the variable's `$(origin)` is undefined or default;
environment values are made simple variables via `$(value)`, byte-exact, and so are
command-line values, first thing in the Makefile (`_CMDLINE_VARS`: `override V :=
$(value V)`, then re-`export`ed as make does): a recursive exported command-line value
ran its `$(shell …)` ~14 times at parse time (measured), so `make X='a$b'` now means the
literal `a$b`, a sub-make included (`_shq_mk` doubles nothing), and their `$(origin)`
reads `override` (use `_CMDLINE_VARS` to ask "from the command line?"); one
consequence: `make MAKEFILES=` (empty, on the command line) is now refused like a set
`MAKEFILES`. ENVIRONMENT values of `RUNTIME_VARS` plus `IMG`, `MANIFESTS`, `MODE`,
`ALLOW_LOCAL_PUSH`, `SSH_AUTH_SOCK` and `HOME` are made simple the
same way (IMG is expanded at parse time by the newline guard; `SSH_AUTH_SOCK` and
`HOME` by `RUN_CREDS`' `$(wildcard)` under `TRUST_CONTAINER=1`). `RUN_EXPORTS`
is resolved into simple variables BEFORE `export`: an exported recursive `$(shell …)`
variable is re-expanded inside every later `$(shell)` and recursed forever (measured
hang). `unexport BASH_ENV ENV CDPATH` covers recipes always and `$(shell)` only on
GNU make ≥ 4.4.

**Publishing is CI-only.** `push-base|java|dotnet|go` and every `*-inline-cache` target
start with `check-local-push` (needs `ALLOW_LOCAL_PUSH=1` from the command line or
shell; a `.env` value is refused, as are `IMAGE_REGISTRY`/`REGISTRY_OWNER` there,
refused by the .env loader at parse time), log in, and run `check-public-image.sh --secrets`
before `docker push`. `ALLOW_GO_PUSH` and `check-go-push` are gone: an
`ALLOW_GO_PUSH` line in `.env` is now an unknown key, refused.
Image, registry and build values reach recipes only `_shq`-quoted, so a backtick or
`$(…)` in them is data: `check-registry` validates a quoted copy of `REGISTRY_OWNER`
(command line or a crafted `origin` URL) and prints it with `%q`; `login` quotes
`REGISTRY_USER`. A newline in `REGISTRY_OWNER`, `IMAGE_REGISTRY`, `UBUNTU_VERSION`,
`IMAGE_*_NAME`, `*_INLINE_CACHE_NAME`, `BASE_IMAGE` or `IMG` is refused at parse time
(`_NL_VARS`; the message names the variable, never the value), since `_shq` cannot
quote across it. Remaining raw pastes are in BACKLOG.md.

## Profiles and the layer rule

`base/profile/` is the shared profile, `COPY --chown`'d into the image user's home:
`.bashrc` (Ubuntu skel + interactive-only additions: `mise activate`, kubectl
completion, vivid colors, one ssh-agent per container that never writes to a
forwarded host agent, then `~/.bashrc.d/*.sh`), `.bash_aliases` (GNU `ls` flags),
`.gitconfig` (placeholder identity, aliases, includes `~/.gitconfig.d/image`,
`~/.gitconfig.d/identity` and `~/.gitconfig.d/runtime`, the last an include of
`/run/docker-ubuntu/gitconfig`), `.gitignore_global` (editor/OS junk
only), `.ssh/config`, `.stCommitMsg` (ships, but unused: `commit.template` is
commented out in `.gitconfig`). A variant's `profile/` ADDS `.bashrc.d/<img>.sh` /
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
its `.mise.toml`, Dockerfile (with the `DEV_*` guard; it needs
`# check=skip=InvalidDefaultArgInFrom` in its leading parser-directive block, canonical:
line 1, when a FROM uses an ARG without a non-empty default), optional `profile/`, and
its Makefile/CI wiring (`check-image-wiring` fails until all of that is complete). Any
apt RUN it adds goes inside the apt-retry loop (`check-apt-retry` fails otherwise).

## Architecture

Four independent build contexts, one per image, layered by `FROM`:

```text
ubuntu:26.04 (UBUNTU_VERSION; pulled as mirror.gcr.io/library/ubuntu@UBUNTU_DIGEST)
  └─ base/   → docker-ubuntu-base   (apt dev tools, docker + podman (run-* opt-ins), mise + base toolchain)
       ├─ java/ → docker-ubuntu-java (Java 25 LTS / Maven / Gradle via mise)
       ├─ go/   → docker-ubuntu-go   (Go toolchain & CLIs via mise, pinned in go/.mise.toml, kubebuilder, goreleaser; no apt package)
       └─ dotnet/ → docker-ubuntu-dotnet (supported .NET SDK lines via mise, pinned in dotnet/.mise.toml, libicu78)
```

Each `<context>/` directory holds a `Dockerfile` and a pinned `.mise.toml`; base also
holds `scripts/` (`entry.sh`, `setup-credentials.sh`, `gpg-rt`, `start-dockerd.sh`), `profile/` and
`build/apt-retry.sh` (build-time only, installed outside the home), inherited by every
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
  `origin` remote of the Makefile's own checkout (`git -C <ROOT>`: `make -C <checkout>
  run-*` from a project yields this repo's owner; only REGISTRY_OWNER and run-* are
  tested from another cwd, lint/build targets still assume the checkout as cwd;
  `check-registry` validates it), so a fork builds on its own base.
  `build-java`/`build-go`/`build-dotnet` depend on `build-base`. No Dockerfile carries a
  `# syntax=` line: with it, BuildKit resolved a FROM tag that existed both locally and
  remotely from the REGISTRY (measured), building a variant on the published base.
- **Ubuntu pull**: base's `FROM` pulls `mirror.gcr.io/library/ubuntu:${UBUNTU_VERSION}@${UBUNTU_DIGEST}`
  (Google's Docker Hub mirror; Docker Hub refused anonymous GitHub-runner pulls on
  2026-12-16). The digest is the docker.io manifest list (measured equal on the
  mirror), so the image is the same; a digest the mirror lacks fails the build.
  mirror.gcr.io answers a tag/digest it has not cached with a 429, so a future
  `UBUNTU_DIGEST` bump can fail build-base with a 429 that is not a rate limit.
  Renovate reads only the `ARG UBUNTU_VERSION`/`ARG UBUNTU_DIGEST` lines (custom
  regex managers; `dockerfile` is not an enabled manager), so the FROM prefix is
  invisible to it.
- **Version pins**: only these live outside mise, each `# renovate:`-annotated:
  `UBUNTU_VERSION` (Makefile, passed `--build-arg`), `MISE_VERSION` (base Dockerfile
  `ARG`), the host-side lint images `HADOLINT_VERSION`/`ACTIONLINT_VERSION`/
  `RENOVATE_VERSION` (Makefile, tag@digest), the CI Trivy CLI `TRIVY_CLI_VERSION`
  (`main.yml` `env:`, handed to `build-images.yml` as an input), the CI cosign CLI
  `COSIGN_VERSION` (`build-images.yml` job `env:`) and the CI SBOM
  generator `SBOM_GENERATOR` (`build-images.yml` job `env:`, tag@digest). The lint tools are not in mise because the `.mise.toml` files are
  image manifests installed INTO the images. Java/Maven/Go/.NET and every other in-image tool
  version live in the `.mise.toml` files — do NOT add language version vars back to the
  Makefile.
- **apt-retry (mirror mid-publish)**: `base/build/apt-retry.sh` is COPYed (0644, sourced,
  never executed) to `/usr/local/lib/docker-ubuntu/apt-retry.sh` before base's first apt
  RUN, into a dir a RUN creates 0755 first (`COPY --chmod` gives the dirs it creates
  the file's mode: measured 0644, untraversable by the image user that sources it in
  go/dotnet); java/go/dotnet inherit it. Every RUN that runs apt or get.docker.com is
  `. <helper> && until { <step>; } >"$APT_RETRY_LOG" 2>&1; do apt_retry_wait "$?"; done && apt_retry_done`:
  the loop is written out (a wrapper command would hide apt-get from hadolint's
  DL3009/DL3015), output goes to a file (no `| tee`: a SHELL without pipefail loses the
  status) and is printed after every attempt. Only a log with `Failed to fetch`,
  `Hash Sum mismatch`, `Mirror sync in progress` or `unexpected size` is retried
  (`APT_RETRY_ATTEMPTS`, default 4; `APT_RETRY_BASE_DELAY`, default 30 s, doubling:
  sleeps 30/60/120 = 210 s per RUN); anything else fails at once; both stops exit
  with the last attempt's own status (apt's 100, curl's, sh's), exhaustion with
  "re-run later". They are constants for the image build, not tunables: no build
  ARG or ENV sets them (do not add one); only `scripts/apt-retry-test.sh`
  overrides them, through the container environment. `Acquire::Retries` and `Acquire::By-Hash force` were
  measured NOT to recover from the CI failure (stale by-path index after a by-hash
  404), and a snapshot pin was rejected: do not add them back. A 404 from ONE bad
  backend (security.ubuntu.com 91.189.91.83, 2026-12-16) is retried only because
  each attempt is a new apt-get that resolves the host again: apt does not try the
  next address on a 404 (measured, apt 3.2.1), so a resolver that always answered
  the bad backend first would defeat the loop. GitHub runners rotate (measured
  2026-12-16, PR #367: 16 lookups gave 9 distinct first addresses on the host,
  91.189.91.83 first in 3; 9 distinct and 0 in a container), so a per-retry
  backend pin is not needed. Worst case 4 RUNs ×
  210 s = 14 min of sleep; the build job's `timeout-minutes: 145` covers it (longest
  measured green job 21m48s). The get.docker.com download also has curl's own
  `--retry 3 --retry-all-errors` (a curl error has no mirror pattern, so the loop
  would not retry it). A retry re-runs the whole get.docker.com script; it warns
  and sleeps 20 s only when `docker` already exists, which a fetch-failed attempt
  does not leave behind (see the base Dockerfile comment).
  `check-apt-retry` (in `make lint`) is the one place these rules are enforced. It
  sees a RUN as an apt step when it runs `apt`/`apt-get`/`aptitude` with
  update, install, reinstall, upgrade, dist-upgrade, full-upgrade, safe-upgrade,
  dselect-upgrade, build-dep or source (option words and values before the verb,
  an absolute path, `sudo`, inside a quoted `bash -c '…'`, the verb ended by any
  non-word character: `update>/dev/null`, `update&&…`), `add-apt-repository`, or
  names get.docker.com in any case. Per such RUN it requires: the helper sourced
  before exactly one loop, the step inside it and none outside, `apt_retry_done`
  after it; the exec form refused (no shell to wrap); `--no-install-recommends` on
  every `apt-get`/`apt install` and `rm -rf /var/lib/apt/lists/*` after the loop
  of a RUN that updates the lists (hadolint's DL3015/DL3009 do not fire behind
  `sudo`); a piped RUN under a same-stage `SHELL` with `-o pipefail` (an inherited
  SHELL counts as none); base COPYs the helper from a source that exists. It
  prints `checked N apt RUN(s) of M RUN(s)` and fails closed on 0. It does NOT
  see: apt run from a script file (`RUN ./install.sh`, a COPY'd installer), a
  variable or command substitution holding the command (`RUN $APT update`), an
  alias or a function, a command word split by quotes (`apt-g'et'`), or apt run
  by another program (a Makefile, a maintainer script); a RUN heredoc and a
  `# escape=` directive are refused (exit 2), not parsed.
- **Reproducible caching**: pinned tools make builds reproducible, so the old `random.org`
  cache-busting `ADD`s were removed; `build-*-inline-cache` targets push a `-cache` tag.
- **No build leftovers in a layer**: every `mise install` RUN (base, java, go,
  dotnet) ends with `rm -rf ~/.cache/mise/downloads-cas` in the SAME RUN (mise's
  download archives; nothing installed links to them, and `mise cache clear` would
  also drop version lists and task caches), and go's also runs
  `go clean -cache -modcache` (the module + build caches the `go:` tools leave)
  before it re-creates `~/go/pkg/mod` (empty; `check-public-image.sh` fails an image
  whose Go caches hold anything). A cleanup in a later RUN would not shrink the image.

### CI

`.github/workflows/main.yml` (`name: CI`) builds, smoke-tests, scans, signs and
**publishes base + java + dotnet + go to GHCR**. Jobs: `changes` (dorny/paths-filter: `images` =
base/java/go/dotnet/scripts/Makefile/.env.example/.gitignore/.hadolint.yaml/.trivyignore*/trivy.y*ml/trivy-secret.y*ml/main.yml/build-images.yml and `*/.mise.toml`, `*/Dockerfile` (a new image dir),
`dotnet` = dotnet/**, scripts/check-dotnet-support.sh, Makefile, main.yml, build-images.yml;
`sbom` = build-images.yml (PR SBOM attestation, below);
`config` = renovate.json/Makefile/workflows/.github/actions/check-net-retry scripts; `docs` = docs/** (README.md is not in it: no gate reads it; runs
static-check only: check-env-test reads `OPTIN_SEE`'s file); changes outside these
paths (LICENSE, …) skip every image/config gate; the secret scan always runs) →
`static-check` (images or docs; ci-pass requires it to succeed then) (`make lint`, incl. the offline check-dotnet-support fixture tests; Trivy fs vuln scan, which therefore runs only when `images` is true), `secrets` (Trivy fs secret scan of the whole tree,
all severities, NO path filter; `trivy.yaml` → `trivy-secret.yaml` disables Trivy's
builtin `markdown` allow rule so *.md files are scanned too) and `config-check`
(`make actionlint` + `make renovate-validate` + `make check-net-retry check-net-retry-test`; needs only `changes` and gates only
`ci-pass`) → `build-pr` (pull_request; token `contents: read`) OR `build-publish`
(push to main or a `v*` tag; `packages: write` + `id-token: write`). Both need
`changes`, `static-check` AND `secrets` (owner decision: nothing builds or publishes
while the repo secret scan is red) and call the reusable
`.github/workflows/build-images.yml` (inputs `publish: false|true` and `sbom`; it declares no
`permissions:`, so it inherits exactly the caller's token). Its single `build` job:
GHCR write probe with the job token (push-scoped token request + blob-upload POST:
build-pr must read DENIED, build-publish ALLOWED, the opened upload session is
DELETEd; runs before any login) → secret-scan canary (a `FROM scratch` image, never
pushed, with a random JWT in a layer file and a random Slack webhook in `ENV`, both
MEDIUM-rated; scanned with the same inputs as the image secret steps and both must be
found by RuleID `jwt-token`/`slack-web-hook`, so a severity filter on those steps turns
it red) → build base+java (with the SBOM attestation when `ATTEST_SBOM`, below) →
`java adds no OS packages` (java's `/var/lib/dpkg/status` sha256 must equal base's,
read with `docker run --pull never --network none`; red names the fix) → smoke → a vuln scan
(`vuln-type: os`, CRITICAL,HIGH) of base only (java and go install no apt package, so
their dpkg database is base's, which their "adds no OS packages" steps enforce; an
apt package in either must bring its vuln scan back) and per image a separate secret scan (all severities, layers + image
config) → GHCR login → push → cosign keyless signing by digest → SBOM
check (base, java) → per image `cosign verify` of the signed digest
(`--certificate-identity-regexp "$SIGNER_IDENTITY_REGEXP"`, a job env equal to
build-images.yml at `refs/heads/main` or `refs/tags/v…`, kept equal to main.yml's
push triggers; `--certificate-github-workflow-repository` the caller's repo; issuer
`token.actions.githubusercontent.com`), then the floating-tag move, in one step → `make check-dotnet-support MODE=--pr` when `dotnet` changed (live
index; a new GA line only warns; placed here so an index outage stops only dotnet/go,
never the base/java publish) → build dotnet (SBOM attestation when `ATTEST_SBOM`) → smoke
dotnet → Trivy vuln + secret scans dotnet → push dotnet → cosign-sign dotnet → SBOM
check dotnet → verify + move dotnet → free disk (`df -h /` before and after) → build
go (SBOM attestation when `ATTEST_SBOM`) → `go adds no OS packages` (same check as
java's) → smoke go → Trivy secret scan of go → push go → cosign-sign go → SBOM check
go → verify + move go → "Check every published package is public" (`!cancelled()`:
one anonymous GHCR pull-token request per image of the Makefile's `PUBLISHED_IMAGES`,
read at run time (exactly one line, `[a-z0-9-]+` words, else it fails); each must
answer HTTP 200; measured: 401 = private (`::error::` says to change visibility),
403 = not found (never pushed), any other code fails with that code) → disk usage. Login, push, sign, SBOM check, verify,
move and public-check steps run only when `inputs.publish` AND
`github.repository == 'AndriyKalashnykov/docker-ubuntu'`: the workflow is public and
callable from any repo. SBOMs: BuildKit writes an SPDX SBOM into each published image
index (`docker build --attest type=sbom,generator=…`, generator
`docker/buildkit-syft-scanner` pinned tag@digest as `SBOM_GENERATOR` in
build-images.yml, pulled from `mirror.gcr.io` (same digest; the depName stays the
Docker Hub name for its release timestamps), Renovate-tracked by the workflow
tag@digest regex manager, 7-day hold, no automerge), on every publish run and on a PR
only when build-images.yml changed (job env `ATTEST_SBOM` = `inputs.publish ||
inputs.sbom`; main.yml passes `sbom: true` from build-publish and the `sbom` filter
from build-pr), so a generator-bump PR still proves the generator runs. It is an attestation manifest listed by the
index, so it lives as long as the image (no workflow artifact, so no run-retention
limit) and the cosign signature of the index digest covers it. Not `cosign attest`:
the base SBOM is ≈29 MB (measured), which `cosign attest` would upload to the
public Rekor log. After each push the check reads it
back by the signed digest (`docker buildx imagetools inspect <ref>@<digest> --format
'{{ json .SBOM.SPDX }}'`, measured on a single-platform index; a missing SBOM reads
as `null`) and requires > 100 packages. A PR run builds with the attestation but
cannot read the SBOM back (no registry copy), so its content is checked only after
the push.
**Network retries (one loop, declared per step).** The retry loop is
`scripts/retry.sh` (`RETRY_ATTEMPTS` 3, `RETRY_WAITS` "10 30", `RETRY_ATTEMPT_TIMEOUT`
600 s, `RETRY_KILL_GRACE` 30 s: each attempt runs under `timeout
--kill-after=<grace>`, in the background of a small wrapper that writes timeout's
pid (its process group) to a pid file and, once timeout returns, KILLs whatever is
left of that group: neither uutils coreutils' timeout (Ubuntu 26.04's default) nor
GNU's (`gnutimeout`) does that when the direct child exits on the TERM (no KILL is
sent then), so a TERM-ignoring grandchild kept tee's pipe open and hung the
attempt under both (measured: `timeout -k 2 1 bash -c 'sh -c "trap \"\" TERM;
sleep 15" & sleep 15' | cat` held the pipe 15 s under uutils 0.10.0 and GNU 9.7);
retry-test (in `make lint`) runs that shape and its other real-timeout cases once
per implementation found and prints each one's `timeout --version`. A 124/137 is
reported as "attempt timed out" only when the attempt ran its full limit, and bash's
"Killed" job notice is kept out of the reported last line. INT/TERM to retry.sh
kills the attempt's whole process group (a signal before the pid file exists: it
polls 1 s, then TERMs the wrapper, which forwards TERM to the group, also when the
TERM came before it forked timeout) and exits 130/143; attempt 1 consumes
stdin, so a retried command must make its own input (check-net-retry refuses a
pipe into a helper); a DENYLIST: everything is retried
except the caller's `--permanent` ERE, exit 3, and `--expect` (an answer such as
"not found", exit 4); exhaustion exits 1, a usage or bad knob 2; worst case =
attempts x (timeout + grace) + the waits; apt-retry.sh is an allowlist by design,
see its header). Under GitHub Actions every retried attempt prints
`::warning title=<--title, default retry>::` (`%`, CR, LF escaped) and success
prints `attempts=N`; static-check's "Self-test retry annotations" step makes its
first attempt fail with `--title retry-selftest` and FAILS unless that warning line
is in the captured stderr. Wrappers: `docker-pull-retry.sh`, `docker-push-retry.sh`
(300 s per attempt; its knobs `DOCKER_PUSH_*` are validated under their own names,
exit 2; the digest is the push's own `<tag>: digest:` line, exactly one, and must be
a local RepoDigest), `publish-image.sh` and `install-tool.sh` (below).
**What is and is not retried, per CI step** (the `# net:` marker of each step is the
record): through the helpers: the Trivy and cosign installs, the Trivy DB prefetch,
the base reuse, the GHCR login (a retry.sh `docker login --password-stdin`;
docker/login-action has no retry), every publish, every cosign sign and every SBOM
read-back. On the tool's own retry (`internal-retry`, evidence in the marker):
actions/checkout (git fetch, 3 attempts), the GHCR write probe (curl `--retry 3
--retry-all-errors --max-time 30`), `make lint`/`actionlint`/`renovate-validate`
(their image pull goes through docker-pull-retry.sh), the .NET support-line check
(curl `--retry`), and the image build steps (for their RUN downloads only).
Duplicated step (contract (c)3, a `uses:` action cannot run under retry.sh):
dorny/paths-filter: attempt 1 `continue-on-error: true`, then a step that waits
15 s and prints `::warning title=retry::`, then attempt 2 only `if:
steps.filter.outcome != 'success'` (same filters, by YAML anchor; each attempt
`timeout-minutes: 2`, so a hung attempt 1 still leaves room for attempt 2 inside
the job's 6 min); the `changes`
outputs take `filter || filter2`, and a second failure fails `changes` and so
ci-pass. Single-shot, accepted: cleanup-runs.yml's `gh run list/delete` (weekly
housekeeping). NOT
retried and not declared anywhere: BuildKit's own `FROM` and SBOM-generator pulls
inside `docker build` (BACKLOG.md). `install-tool.sh [--verify-signature] <trivy|
cosign> <vX.Y.Z>` replaces trivy-action's single-shot setup and cosign-installer (retried, no --max-time):
every download through retry.sh (3 attempts, waits 5/15 s, a ::warning per retry,
HTTP 404 permanent; per attempt one curl with its own retry off, `--max-time 90`,
a stall guard, retry.sh's timeout = max-time + 15 s: 350 s per download; curl's
`--retry-max-time 60` under `--max-time 120` meant a transfer that hit --max-time
was never retried, measured), sha256 against the release's checksums file, the
version asserted (`trivy --version` / `cosign version`), knobs `INSTALL_TOOL_*`. Trust: static-check and secrets install trivy with integrity only
(the checksums file comes from the same release, as the action's own setup does);
the build job installs cosign first (integrity only, a step down from
cosign-installer's bootstrap verification: the header says why) and then trivy with
`--verify-signature`, which checks the checksums file's Sigstore bundle with `cosign
verify-blob` against Trivy's release workflow identity. `COSIGN_VERSION` (job env in
build-images.yml) is Renovate-tracked, 7-day hold, no automerge.
`publish-image.sh <repo> <version> sha-<7>` (then, after signing,
`publish-image.sh --tags-only <repo> sha-<7> <floating...>`; a key other than
`sha-<7 hex>` is refused, exit 2, in every mode): if `sha-<7>` is in GHCR
the run pushes nothing and reuses that digest, but only when its
`org.opencontainers.image.revision` label (set by every CI build to `GITHUB_SHA`)
equals `PUBLISH_REVISION` (default `GITHUB_SHA`); else it uploads once as `sha-<7>`
(the local image must carry that revision AND `org.opencontainers.image.title` =
the repo's last path segment: every CI build passes its own `--label` flags, and a
variant without them would inherit base's labels, whose revision is the same
commit, so only the per-image title makes the check per image). `sha-<7>` is
uploaded once per commit; a re-run never re-uploads it. The floating tags (`26.04`,
`latest`) move only from `refs/heads/main` and only FORWARD: per tag, its current
digest's revision label must be an ancestor of, or equal to, `PUBLISH_REVISION`
(`gh api repos/<PUBLISH_REPO>/compare/<cur>...<this> --jq .status` under retry,
`ahead`/`identical`; GH_TOKEN = the job token; not `git merge-base`, the checkout
is depth 1); an absent tag, one without the label, or one already at this commit
moves; a label that is not a 40-hex commit, `behind`, `diverged` or
an unknown commit (HTTP 404/422) keeps it with `::warning title=publish::`, but a
404/422 reads as "unknown" only after `gh api repos/<PUBLISH_REPO>/commits/<this>`
returned this run's own commit (any failure there fails the run), and an image
config with no config object fails instead of reading as "no label". Then it
is pointed at the digest registry-side with `imagetools create` and read back
(`REGISTRY_READBACK_ATTEMPTS` 3, `REGISTRY_READBACK_WAIT` 5 s). build-images.yml
pushes `sha-<7>`, cosign-signs that digest, and only then runs `--tags-only`
with the signed digest as `PUBLISH_EXPECT_DIGEST` (required there; it refuses an
absent `sha-<7>`, and exits 1 before writing any tag when `sha-<7>` is at another
digest), then checks it printed the signed digest, so in CI `26.04`/`latest` never
name an unsigned digest. A local `make push-*` with `ALLOW_LOCAL_PUSH=1` writes an
unsigned `26.04` directly. The push call refuses any tag after `sha-<7>` (exit 2),
so floating tags move only through `--tags-only`, after signing. A failed base move
skips every later step except the `if: always()` cleanups (Disk usage, Log out of
GHCR): java's move, dotnet and go are skipped; a rerun completes them. The rule
before #371 ("only while this commit is the remote head of the ref", an
ls-remote) moved tags backwards for an older commit's re-run and left `latest`
stale when a docs-only commit landed mid-publish: do not bring it back. Only a registry answer ending in `: not found` or
holding `manifest unknown` is "absent"; any other failure stops. Registry reads use
`REGISTRY_READ_ATTEMPTS`/`_WAITS`/`_ATTEMPT_TIMEOUT`/`_KILL_GRACE` (validated, exit
2). `--reuse-local` pulls a published base by digest and tags it as the variants'
FROM before the build, so a re-run builds on the base users have. A first publish
of a commit from main runs: `--reuse-local` first (`sha-<7>` of base absent: "is
not published: nothing to reuse"), then `sha-<7>` absent, local label check,
push; then
`--tags-only`: `sha-<7>` present at the signed digest, its remote label, and per
floating tag its current digest and label, then `imagetools create` and read-back.
The commits-API check and the compare run only when the tag's current image carries
another commit's 40-hex label: 7a6c064's own publish (the first whose images carry
the label) took the "no label" arm. The compare is proven in CI: main's publish run
50005520076 (e1ad846, 2026-12-17) logged `an ancestor of … (ahead): moving it
forward` for all six floating tags (`26.04` and `latest` of base, java, dotnet) and
moved each. Proven by
fixtures only (`docker-push-retry-test`: stub docker and gh, no registry, no
GitHub), never yet by CI: reuse of a present `sha-<7>`
and its label refusal (another revision, or none), both also exercised by one local
registry:2 run before the compare rule existed; a floating tag already at the
digest; `--reuse-local`'s pull; every keep arm (`behind`, `diverged`, unknown
commit, a label that is not a commit); a failing commits-API read; `--tags-only`'s
refusals (`sha-<7>` absent, or at a digest other than the signed one). What a real
run must confirm, and how: BACKLOG.md "Publish paths proven only by fixtures". A published
digest whose SBOM check fails is already pushed and signed; a re-run reuses it, so
the fix needs a new commit. The publishing job (`build-publish`) is in the fixed
concurrency group `publish-ghcr` (cancel-in-progress false; PR runs are not in it):
GitHub keeps one pending job per group, so a third queued publish replaces the
second, which ends `cancelled`. A final `if: always()` step runs `docker logout
ghcr.io`. Every wrapped step's comment carries its budget arithmetic (< its
`timeout-minutes`; job timeouts are the sum of their steps': static-check 52,
secrets 30, config-check 30; build job 145, its arithmetic in build-images.yml).
`scripts/check-net-retry.sh` (in lint AND in config-check, whose `config` filter
holds the workflows, `.github/actions/**`, the Makefile and the gate's own scripts;
fixtures `check-net-retry-test`) requires a `# net: none|retry-helper|internal-retry
<evidence>|single-shot <reason>` marker as the FIRST line inside every workflow (and
`.github/actions/**/action.yml`) step (every list item of a `steps:` list is a step;
one with no unquoted block-style `run:`/`uses:` key, a quoted key or a flow mapping
fails), a helper call at a command position of every `retry-helper` step's run:
script (not in an assignment, not as an argument, not inside a quoted string
unless in a `$(…)` within double quotes; the run: script read from a block, a
plain scalar folded over its continuation lines, or `run :`; a multi-line quoted
scalar, a one-line double-quoted one holding a backslash, and text after a closing
quote other than ` # comment` are refused; a helper inside `$(…)`, backticks or
`( )` covers only what is inside them; `$'…'` is modelled as quoting; a heredoc
body ends at its terminator, so its quotes cannot desync the code after it (the
delimiter's quotes and backslashes removed as bash does: `E"O"F` is EOF); a body
fed to a shell word is scanned as code, any other line by line as data, which a
helper inside cannot satisfy for retry-helper, the Trivy prefetch or the counts;
only an unterminated body runs on to the end; `<<` inside `$(( ))` is a shift),
no pipe into a helper, the Trivy install (`install-tool.sh … trivy`) before every
trivy-action (a trivy-action with no `scanners:` counts as a vuln scan), and refuses
a `steps` key it cannot parse (quoted, anchored, flow) or a `runs-on:` file with zero
parsed steps. Its BACKSTOP (the marker is the control): over every `run:` script and
Makefile recipe, a network command at a command position (after `FOO=1`, `sudo`,
`if`/`then`, `!`, `timeout N`, `command`/`exec`/`env`/`xargs`, an absolute path, or
as `$(DOCKER)`/`${DOCKER}`/`$DOCKER`) fails unless a helper runs it earlier in the
same command: in workflows `docker [image] push|pull|login`, `docker buildx
imagetools`, `cosign sign*|verify*`, crane, oras, skopeo, `helm push|pull`, wget and
curl without `--retry N` (N >= 1); an echo/printf holding `$(` or a backtick is
scanned; in the Makefile `docker push|pull` (the `define run-image` pull of an
absent image is exempt by name: interactive, local-only); in every `scripts/*.sh`
except `retry.sh`, `docker-push-retry.sh`, `docker-pull-retry.sh` (they run the
tool themselves) and the `*-test.sh` harnesses, the same list at a strict command
position (also a case arm's `) `, `nohup`/`stdbuf`, `"docker"`, `'docker'`, `\docker`; never inside a
quoted string) (it prints scripts scanned N of M and their non-comment lines, and
fails closed on 0 lines). Relative `--workflows`/`--makefile`/
`--scripts` are the caller's paths. Its header lists what it cannot see (whether a
declaration is true, a tool not on the list, `run: make X` beyond the Makefile
scan, a tool inside a quoted `bash -c` in a script, the test harnesses).
In the images: the mise.run and get.docker.com curls retry with `--max-time` into
a FILE, then run it (a curl retry into `| sh` splices the failed attempt's partial
body in front of the full one: measured, curl 8.18.0), the github.com `ssh-keyscan` retries 3x
before its fingerprint check, and go's `mise install` retries up to 3 times on a
network form in its output (`Get "<url>": EOF`, connection reset, i/o or TLS
timeout, DNS failure, 502/503/504) or a bounded-out attempt (`timeout 900`, rc
124/137): go does not retry a GOPROXY fetch (measured, go 1.27.5).
At trivy 0.77.0 `--scanners secret` reports image-config secrets with or without
`TRIVY_IMAGE_CONFIG_SCANNERS: secret` (measured); the env var stays on every image
secret step as a belt, and the canary does not test it. `ci-pass` (the single
required check) needs all six jobs, fails on any failure/cancel, requires
`changes.outputs.images` and `.docs` to be `true`/`false`, requires `static-check`
to have succeeded when either is true, maps push → `build-publish` and
pull_request → `build-pr` (that one must have succeeded when `images` is true), and
fails on any other event. dotnet and go run after
the base/java publish so a dotnet- or go-only failure turns the job red without blocking
that publish. `.github/workflows/dotnet-support.yml` runs `make check-dotnet-support`
(strict) weekly (cron) and on `workflow_dispatch`; red means a .NET line must be added
or dropped in `dotnet/.mise.toml`. The GHCR login comes after the
base/java scans so those scanners never run with registry credentials on disk; the
dotnet and go scans run after it. On a publish run the token (packages: write,
id-token: write) is in-process for the whole job (see BACKLOG.md); PR runs never hold
it. `trivy-secret.yaml` also holds the image-only false-positive allows (Maven's
stock settings.xml, Go stdlib test keys). Trivy's CLI is pinned by `TRIVY_CLI_VERSION` (Renovate, 7-day hold). No Docker
layer cache on purpose: apt and get.docker.com are unpinned, so a replayed layer would
ship stale packages behind a green scan. Push happens on every `push` event (main and `v*`
tags; PRs build+scan but don't push/sign). `cleanup-runs.yml` prunes old runs via `gh`. `ubuntu-latest` is Ubuntu 26.04 (run 49894251570, 2026-12-16). Renovate
(`renovate.json`) updates the Ubuntu tag (+ its pinned digest), Action SHAs, the mise
ARG, every mise-pinned tool, the Makefile lint images (tag + digest), the CI Trivy
CLI (`TRIVY_CLI_VERSION`), the CI cosign CLI (`COSIGN_VERSION`) and the CI SBOM generator
(`SBOM_GENERATOR`, tag + digest).
java has its own Renovate group (`java temurin`), separate
from the `mise tools` group; the .NET SDK lines have theirs (`dotnet sdk`, 3-day hold,
majors disabled, tracked by the per-line `# renovate:` regex manager because the mise
manager reports dotnet as unsupported-datasource). GitHub Actions bumps (version and
digest, majors included) share the `github-actions` group with a 7-day hold. The rule
sits after the 3-day major rule, which would otherwise win for action majors. It
does not stop an existing tag being moved onto a back-dated commit: renovate.json says
why, and how to unblock an update stuck as pending.
The Dependency Dashboard's "Detected Dependencies" lists every update Renovate found,
including ones a rule disables (`dotnet-sdk` major bumps); branches are planned only after
disabled updates are filtered. "Pending Status Checks" entries are `minimumReleaseAge`
holds, not failures. Read-only local check of what it would do:
`GITHUB_COM_TOKEN="$(gh auth token)" docker run --rm -e GITHUB_COM_TOKEN -e
LOG_LEVEL=debug -e LOG_FORMAT=json -v "$PWD":/repo:ro -w /repo
ghcr.io/renovatebot/renovate:<RENOVATE_VERSION> --platform=local --dry-run=lookup`, and read the
"flattened updates found" and "Returning N branch(es)" lines. `mise latest <tool>` can lag
upstream by about a day; for freshness use `gh api repos/<owner>/<repo>/releases/latest`
or that lookup.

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

See [BACKLOG.md](./BACKLOG.md) (task state; read it when you pick up work).
