# Improvement Backlog

Open work for this repository: what is not done yet, why, and what a fix must
respect. This file holds task state; [CLAUDE.md](./CLAUDE.md) holds the conventions
a change must follow. Remove an item in the change that completes it.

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
- **Publish go from CI** — the go image carries no identity or credential of the
  owner (see "Identity and credentials" in CLAUDE.md), but a secret-surface decision
  remains: PostgreSQL pulls in `ssl-cert`, so the go image ships
  `/etc/ssl/private/ssl-cert-snakeoil.key`, and publishing go would publish one
  private TLS key shared by everyone who pulls the image (`check-public-image.sh`
  allows it only at that exact path while `ssl-cert` is installed, and its stated
  reason is that go is never published). Decide first: remove the key (and prove PostgreSQL still
  starts) or accept and document it; only then add go to the push/sign steps. Still
  local-only by policy; CI already builds, smoke-tests and secret-scans go.
- **Split publish into its own job** — the `build` job currently holds `packages: write`
  plus `id-token: write` for every step, including the Trivy scans and the go build. Move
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
- **`make cleanup` is host-wide** — after `delete-*` it force-removes every `<none>`
  image, every exited container, every non-default bridge network and every dangling
  volume on the host, then runs `docker builder prune -af`, whoever created them.
  Scope it to what this repo's builds created (same `--iidfile` record as above) and
  leave the rest of the host alone.
- **`make smoke-red` does not run in CI** — no workflow calls it (it needs base, java
  and dotnet built), so a change that blinds a smoke or `check-public-image.sh` check
  stays green until someone runs it by hand. Wire it into the `build` job after the
  dotnet smoke, or a job of its own.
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
- **`--tmpfs uid=` under rootless Docker or userns-remap is UNVERIFIED** — `make run-*`
  mounts `/run/docker-ubuntu` with `uid=`/`gid=` taken from the image; whether those
  map to the image user inside the container (so setup's ownership gate passes) on a
  rootless daemon or with `userns-remap` has not been measured. If the gate fails
  there, the container degrades to identity only (setup prints the reason and the flag on
  stderr).
- **Widen the `check-public-image.sh` scans** — each is a place a credential can sit
  unseen today:
  - content scan only to `find -maxdepth 4` and only `/root`, `/home`, `/etc/skel`,
    `/etc/profile.d`: a deeper file, or one under `/opt`, `/usr/local`, `/srv` or
    `/var`, is never read;
  - git include targets: enumerate every `include`/`includeIf` path and scan it,
    since the probe only sees conditions it happens to satisfy;
  - URL userinfo (`https://user:secret@host`) in `http.proxy` and in file contents
    matches neither the git probe nor the name/token rules;
  - the snakeoil key is allowed by path while `ssl-cert` is installed: match its
    public key against the one `ssl-cert` generated, so another key planted at that
    path fails;
  - the Trivy `ssl-cert-snakeoil` allow rule in `trivy-secret.yaml` is path-only too.
- **Prove `TRIVY_IMAGE_CONFIG_SCANNERS: secret` takes effect** — the image scan steps
  set it because the pinned trivy-action has no input for it; that the CLI (pinned
  `v0.77.0`) honours the variable is unmeasured: RED-prove it locally on that version
  (an image whose config carries a token) and confirm it in a real CI run's log.
- **`run-image` reads `DEV_UID`/`DEV_GID` by tag, then runs the tag** — a re-tag or
  pull between the two makes the tmpfs owner come from a different image than the
  one that runs; resolve the image ID once and use it for both.
- **`--volumes-from` a `run-*` container carries `/run/secrets/*`** (pre-existing) —
  any container started with it reads the PAT and passwords; `run-go`'s fixed
  `--name docker-ubuntu-go` makes it easy to target. Needs docker access (root on
  the host), so document it or drop the fixed name.
- **Four defence-in-depth reader checks have no smoke leg** — the ownership/symlink
  checks on the reader side (`entry.sh` and `.bashrc` before exporting `GNUPGHOME`,
  `.bashrc` before `ssh-add`, `gpg-rt` before running gpg) are not RED-proven, so a
  regression there would stay green; add a leg that plants a foreign or symlinked
  `RT/gnupg` or key for each.
- **Any Makefile variable can be overridden on the make command line**
  (pre-existing), `SECRET_VARS` included: `make run-go SECRET_VARS=` would empty the
  list the secret guards and the `check-env` grep read. Command-line access already
  means the caller controls make, but pin the guard lists (`override`) so a typo
  cannot switch them off.
- **smoke-red `s13` regex also matches `s10`'s output** — its single pattern
  (`bare-identity:[EMAIL=user@test.com|`) can be satisfied by another leg's failure,
  so `s13` may pass for the wrong reason; add an `s13`-specific `&&&` part.
- **Older smoke legs run unlabelled containers** — only the newer legs use the
  labelled `dr` wrapper, so a container left behind by an interrupted smoke cannot
  be found and removed by label. Route every `docker run` in
  `scripts/smoke-image.sh` through `dr`.
- **The hostile-value probe for `_shq` on the image name was never run** —
  `run-image` now single-quotes the image name, but no case passes an image name with
  `'`, `$(…)` or a space through it (check-env-test proves this only for a host key
  path); add one with the stub docker.
- **Stale `docker-ubuntu.*` secret dirs** after a SIGKILL/OOM of `make run-*` are not
  swept (0700, documented in README); a sweep of dirs owned by you whose container
  no longer exists would close it.
- **Old GHCR image versions** published before this work still carry the old default
  user and root passwords, in their history (build args) and as live passwords
  (default values, not personal). List with
  `gh api /users/<owner>/packages/container/docker-ubuntu-base/versions` and delete
  or document them.
- **`gitleaks`/Trivy on an armored PGP private key** in the tree is UNVERIFIED;
  `.gitignore` now blocks `*.key`/`*ownertrust*.txt`.
- **`cleanup-runs.yml` prunes across all workflows**, not per workflow: a quiet weekly
  workflow (`dotnet-support.yml`) can lose its run history. Keep the newest N per workflow.
- **Private package repositories (idea round done, both reviews REVISE; revised design
  follows)** — private package repositories for go/java/dotnet via `.env`, in a
  separate PR. Owner answers: servers = GitHub (repos + Packages), self-hosted
  Nexus/Artifactory, a self-hosted git server; reads need a token; public CA certs
  (no private-CA input). Revised design from the two reviews:
  - **Maven:** image symlink `~/.m2/settings.xml` → `$RT/maven/settings.xml` (dangling
    is harmless, measured); default = repository+pluginRepository in an active profile
    (keeps Central); `MAVEN_MIRROR_OF` (`external:*`/`central`) only on request;
    https only; XML-escape every value; refuse `${` (Maven interpolates it, measured).
    Not `MAVEN_ARGS`/`-gs` (missing file = hard fail; `-gs` drops the HTTP blocker).
  - **Gradle:** `~/.gradle/init.d/` script that branches on `repositoriesMode`
    (settings repo in `beforeSettings`; `allprojects` only under PREFER_PROJECT), every
    file read guarded with `canRead()`, password read raw from `/run/secrets`; do not
    touch `pluginManagement`. The reviewer's working prototype (`initC.gradle`) lived
    in a scratchpad and is gone: re-derive it and re-measure in all three modes.
  - **NuGet:** NO symlink (breaks `dotnet restore` without the entrypoint, measured);
    use the additive `~/.nuget/NuGet/config/*.Config` or
    `ENV NUGET_COMMON_APPLICATION_DATA=$RT/nuget` (both measured to merge, nuget.org
    kept); `packageSourceMapping` with `NUGET_SOURCE_PACKAGE_PATTERNS`; refuse `%`.
  - **Go / git hosts:** pass `GOPROXY`/`GONOSUMDB`/`GOINSECURE` by name; per-host
    credentials via a read-only git credential-store file (`GIT_CREDENTIALS_FILE`)
    behind a get-only helper, never one token for all hosts; `GOAUTH` for Go's own
    HTTPS (default `netrc`) is UNVERIFIED — measure before relying on it.
  - **Secrets:** `SECRET_VARS` and `ENV_SPEC` (the `.env` loader's KEY:class list) now
    exist in the Makefile and the `check-env` grep is derived from `SECRET_VARS`, but
    the `run-image` secret mounts still list the secrets by hand: turn `SECRET_VARS`
    into a registry (var → `/run/secrets` file) and derive the mounts from it. New non-secret vars join
    `ENV_FILE_VARS` with a value class (the loader refuses any unknown key) and
    `RUN_EXPORTS`; reject URLs with userinfo or token query params; refuse `http://`
    when a credential is present (Maven sends Basic auth over http, measured); extend
    check-public-image to the new variables and files; smoke the CONFIGURED arm
    offline (fake secret, all three Gradle modes, NuGet source list) and the
    unconfigured arm without the entrypoint.
  - Names (tool's own terms): `MAVEN_REPOSITORY_URL/ID/USERNAME`, `MAVEN_MIRROR_OF`,
    `GRADLE_*` reuse the Maven repo, `NUGET_SOURCE_URL/NAME/USERNAME/PACKAGE_PATTERNS`;
    one token per server (`GITHUB_PAT` for `*.pkg.github.com`, needs a classic PAT
    with `read:packages`).
- **The Makefile's parse-time `docker images` calls write CLI warnings to stderr** on
  newer docker (seen on GitHub runners: "This output is designed for human
  readability…"), which pollutes every `make` output; send their stderr to
  `/dev/null` or move them into the recipes that use them.
