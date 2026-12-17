# Improvement Backlog

Open work for this repository: what is not done yet, why, and what a fix must
respect. This file holds task state; [CLAUDE.md](./CLAUDE.md) holds the conventions
a change must follow. Remove an item in the change that completes it.

- **BuildKit's own pulls are not retried** — `docker build` pulls each `FROM`
  (mirror.gcr.io/library/ubuntu for base, the local base for the variants) and,
  with `--attest type=sbom`, the SBOM generator image, and no wrapper sees those
  pulls (`scripts/check-net-retry.sh` marks the build steps `internal-retry` for
  their RUN downloads only). Unmeasured: whether BuildKit retries a reset on a
  layer fetch. Measure with the tier-B flaky proxy (a registry:2 behind a
  resetting proxy as the FROM source); if it does not retry, pre-pull the FROM and
  the generator through `scripts/docker-pull-retry.sh` before the build.

- **Trivy DB download fallback is partial** — trivy 0.77.0 falls back from
  mirror.gcr.io to ghcr.io only on a temporary transport error
  (pkg/oci/artifact.go `shouldTryOtherRepo`); the CI prefetch wraps the whole
  download in `scripts/retry.sh` (3 attempts), so a non-temporary error on one
  repository is retried against the same one. Unmeasured whether a 429 from
  mirror.gcr.io counts as temporary there.

- **Publish paths proven only by fixtures** — #371 (7a6c064) made publishing
  idempotent and forward-only; these paths have run only in
  `scripts/docker-push-retry-test.sh` (stub docker and gh) or not at all. Each
  needs one real run; drop the sub-item when its run is read.
  (a) A rerun of a fully published commit. Verify: `gh run rerun <id>` of the
  NEWEST publish run from main (the one whose `sha-<7>` `:latest` names now; a
  rerun of an older run reaches `may_move`, where the compare answers `behind` and
  keeps each tag with a `::warning`, not `already points at`); its log shows
  "Reuse the base an earlier attempt of this commit published" pulling the base,
  `already published at … NOT pushing` (reuse of `sha-<7>`), a cosign sign of
  the same digest, and `already points at` for every floating tag. Done when
  the rerun is green and the `sha-<7>`, `26.04` and `latest` digests equal the
  first run's.
  (b) The paths-filter second attempt (main.yml `changes`), which runs only when
  attempt 1 fails. A throwaway branch runs as `pull_request` (`push` triggers only
  main and `v*`), and there paths-filter ignores `base:` whenever a token is set
  (its `token` defaults to `github.token`; src/main.ts:101-107 at the pinned
  ceb8a2b), so an invalid `base:` would NOT fail attempt 1. Verify: on a
  throwaway branch's PR, add `list-files: bogus` to attempt 1's `with:` only,
  which main.ts:35-41 rejects with `setFailed` before any API call (source-read,
  until the run proves it), and read the run. Done when the retry warning
  prints, attempt 2 succeeds, and `changes` outputs come from `filter2`.
  (c) Whether a TIMED-OUT `continue-on-error` step reads `outcome != 'success'`.
  The runner source records a step timeout as Failed (so attempt 2 runs);
  unmeasured. Verify: the same throwaway branch with attempt 1 made to hang past
  its `timeout-minutes: 2`. Attempt 1's `with:` holds the YAML anchor
  `&paths-filters` that attempt 2's `*paths-filters` aliases, so replacing
  attempt 1 (e.g. by a `sleep` step id'd `filter`) breaks the workflow's parse:
  either move the anchor to attempt 2 first, or keep the step and make it hang
  another way. Done when attempt 2 runs after the timeout; if it does not, the
  `if:` must key on something a timed-out attempt 1 leaves behind (e.g. its
  empty `images` output), proven by the same branch run.
  (d) go's first publish, the first CI push of a GHCR package that does not exist
  yet. The GHCR write probe asks only about `docker-ubuntu-base`, so nothing has
  shown that the job token may create `docker-ubuntu-go`. Verify: the first main
  publish run after go was added. Done when "Publish go (sha-<7>)" pushed. If
  `publish-image.sh` reads `denied`/`unauthorized` for the absent package and
  stops, the owner creates the package with a throwaway NON-floating tag (not
  `make push-go`: it pushes an unsigned, CI-unlabelled `26.04`):
  `make build-go && make login && ./scripts/check-public-image.sh --secrets
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04 && docker tag
  ghcr.io/andriykalashnykov/docker-ubuntu-go:26.04
  ghcr.io/andriykalashnykov/docker-ubuntu-go:bootstrap && docker push
  ghcr.io/andriykalashnykov/docker-ubuntu-go:bootstrap`. Then, on the package's
  page > Package settings: under "Manage Actions access", "Add repository" this
  repository with the role "Write"; under "Danger Zone", "Change visibility" to
  Public (irreversible; done before the rerun so the public check passes); rerun
  the failed publish job (it pushes `sha-<7>`, signs it, and moves `26.04` and
  `latest` to the signed digest); then delete the package version tagged
  `bootstrap` (the package's versions list, or the REST call
  `DELETE /user/packages/container/docker-ubuntu-go/versions/<id>` with a token
  that has `delete:packages`). UI names from docs.github.com "Configuring a
  package's access control and visibility", read 2026-12-17.
  (e) The visibility of a package the job token created: the "Check every
  published package is public" step turns main red while `docker-ubuntu-go` is
  private, until the owner makes it public. Its anonymous pull-token request
  answers 403 for a missing (never pushed) package, 401 for a private one and
  200 for a public one (measured against GHCR), and its `::error::` names the
  case (401: private, change visibility; 403: not found, read the earlier
  steps). Done when that step is green on a main run with go published.
  (f) go's push time at about 8 GB: each push attempt has 300 s
  (`scripts/docker-push-retry.sh`), and the build job's 145 min includes an
  unmeasured 10 min allowance for go's push, sign, verify and tag move. Done when
  the first go publish's step times are read and the allowance replaced by them.
  (g) The `cosign verify` before every floating-tag move (`SIGNER_IDENTITY_REGEXP`
  in build-images.yml) has never run in CI. Done when the first main publish run
  after it verified all four images and moved their tags.

- **apt-retry fallback to snapshot.ubuntu.com** — when the loop exhausts, a
  fallback to `snapshot.ubuntu.com` (a consistent, dated archive) would build
  instead of failing. Blocked by a CA bootstrap problem: the bare `ubuntu` image
  has no `ca-certificates`, and snapshot is https-only, so the first apt run cannot
  reach it. A pin to a snapshot was rejected for the main path (stale security
  updates); a fallback-only use still needs the CA problem solved (e.g. a COPY of
  a pinned CA bundle) and a RED-proven test against the fake mirror
  (`scripts/apt-retry-test.sh`).

- **apt `mirror+file:` source list** — apt's `mirror+file:` method takes a list of
  mirrors and moves to the next on a failed fetch. Unmeasured against this failure
  class (a stale index served with a 200 from one mirror is not a "failed fetch"
  until the size check); measure it with the fake mirror before adopting.

- **podman nested uses slirp4netns (deprecated upstream)** — `PODMAN_NESTED=1`
  networks through slirp4netns because `base/profile/.config/containers/containers.conf`
  sets `default_rootless_network_cmd = "slirp4netns"`: passt (podman's default
  rootless network since 5.0) is not in the image, since base installs podman with
  `--no-install-recommends` and passt is only a Recommends of it. Upstream has
  deprecated slirp4netns. Fix: install `passt` explicitly in the base apt layer,
  drop the containers.conf override, check whether `--device /dev/net/tun` is still
  needed, and change the smoke's `podman-nested` leg from `NET=slirp4netns` to
  `NET=pasta` (it already runs a container, so a broken network fails it).

- **`PUBLISHED_IMAGES` is mirrored in CI with no alignment gate** — the set of
  published images (base, java, dotnet, go) lives in two homes: the Makefile's
  `PUBLISHED_IMAGES` (drives `build-push-all`, the `check-local-push` message,
  the run-* failed-pull "use the upstream images" hint, and the image list of
  build-images.yml's "Check every published package is public" step, which reads
  it from the Makefile at run time and fails unless it finds exactly one such
  line of `[a-z0-9-]+` words) and the hand-written per-image "Publish <img>
  (sha-<7>)" steps of `.github/workflows/build-images.yml`. Publishing a fifth
  image in CI without adding it to the Makefile leaves the hint, `build-push-all`
  and the public check without it, silently (the reverse, a Makefile name with
  no publish step, turns the public check red with "not found"). Fix: a check
  (e.g. in `check-image-wiring`) that the images the publish steps push equal the
  Makefile's `PUBLISHED_IMAGES`, RED-proven by a fixture that drops one.

- **`run-*` with a remote Docker daemon mounts the wrong host's paths** — every
  `-v` source `run-*` passes (the `DOCKER_SOCKET_PATH`/`PODMAN_SOCKET_PATH` sockets,
  secret files, key files, the `WORKSPACE` project dir) is checked on the client filesystem
  (`[ -S ]`, `$(wildcard)`) but resolved by the daemon on ITS host. With
  `DOCKER_HOST` or a `tcp://`/`ssh://` context, the checks pass against local files
  while the daemon mounts whatever sits at those paths remotely (or creates empty
  dirs). Only `DOCKER_SOCKET=1` without `DOCKER_SOCKET_PATH` refuses a non-unix
  context today. Fix: refuse a non-local endpoint for every `run-*` (resolve
  `DOCKER_HOST`, then `docker context inspect`), with a check-env-test case per
  form. docs/containers.md and the context refusals tell users `docker context use default`.

- **`-v` host paths are not checked for `:`** — `docker run -v SRC:DST[:OPTS]` splits
  on `:`, so a host path containing one mounts the wrong source or fails. 0 of the 6
  older bind sites in `run-image` refuse it: `SSH_AUTH_SOCK`, `~/.ssh/id_*`,
  `HOST_GPG_AGENT_SOCK`, `GPG_SECRET_KEY_FILE`, `GPG_OWNERTRUST_FILE` (and the
  secret-file tmpfs dir under `XDG_RUNTIME_DIR`). The container opt-in socket paths
  (`DOCKER_SOCKET_PATH`, `PODMAN_SOCKET_PATH`) already do (`sock_gid` refuses `:` and
  `,`), and `WORKSPACE` uses `--mount` (`:` is safe there; `,` and `"` are refused). Fix: extend
  `check-host-paths` (or switch those mounts to `--mount type=bind,source=…`, which
  then needs `,` refused instead) with a check-env-test case per site.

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
  QEMU/native-arm-runner choice. The CI SBOM check's `{{ json .SBOM.SPDX }}`
  template was measured on a single-platform index only; re-measure it per platform.
- **Publish runs still hold write rights for the whole job** — PR runs now build with a
  `contents: read` token (`build-pr` in `main.yml`), but on a push the single `build`
  job of `build-images.yml` (called by `build-publish`) holds `packages: write` plus
  `id-token: write` for every step, including the Trivy scans and the dotnet/go builds.
  The remaining fix is a separate publish job that alone gets those permissions, with
  the images handed over from a `contents: read` build job. Deferred: handing over by
  artifact means `docker save` of the four published images (base, java and
  dotnet were about 2.25 GB; go, the largest, is not measured), a
  publish job after the whole build breaks the rule that a dotnet- or go-only failure
  never blocks the base/java publish, and the decisive path (push + sign from the
  handed-over images) cannot run before merge.
- **The in-image SBOM is checked only after it is pushed and signed** — build-images.yml
  builds base/java/dotnet/go with `--attest type=sbom` and reads the SBOM back from GHCR
  by the signed index digest, so a generator that yields an empty or missing SBOM is
  caught only after the image is published, and PR runs never check its content.
  `docker image inspect` and the Engine API show only that the index has an
  attestation manifest (provenance has one too), and `docker buildx history inspect
  attachment` does not list the SBOM. What does work, measured: `docker save` of the
  image includes the attestation manifest and its in-toto SBOM blob, and streaming
  the base image's save through `tar -t` took 14 s locally. Fix: a pre-push step (PR
  and publish) that streams `docker save` and extracts only the SBOM blob (index ->
  attestation manifest -> layer with predicate type `https://spdx.dev/Document`),
  then applies the same > 100-package floor. Separately, the Makefile's local push
  targets (`push-*`, `*-inline-cache`, behind `ALLOW_LOCAL_PUSH=1`) build without
  `--attest`, so a locally pushed image has no SBOM.
- **"Free disk before go build" reclaims about 1 GB, not what its comment implies** —
  the comment above that step in `build-images.yml` says Trivy's go scan saves ~8 GB
  and that java (~5.8 GB) and dotnet (~6.1 GB) are done by now, implying that removing
  them frees that space. Measured on the first main run after #345 (commit c02159c),
  `df -h /` on a 145G root: before 74G used / 72G avail, after 73G used / 72G avail
  (about 1 GB reclaimed); after the go build 78G used / 68G avail. The runner had
  ~72 GB free anyway. Likely cause (UNVERIFIED): java and dotnet share most layers
  with base, which stays (go builds FROM it), so removing their tags frees only their
  own top layers. Done when: the comment states the measured reclaim, or the step is
  dropped because go still builds and scans with the measured headroom; decide from
  the `df` numbers of a run, not from image sizes.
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
  stays green until someone runs it by hand. Wire it into the `build` job of
  `build-images.yml` after the dotnet smoke, or a job of its own.
- **.NET SDK library CVEs are not gated** — the dotnet Trivy image scan is `vuln-type: os`
  like base/java; a `--pkg-types library` scan found 61 `dotnet-core` targets under
  `dotnet-root` (incl. a fixable HIGH in a 10.0.405 SDK tool whose fix needs a newer SDK
  than Microsoft has shipped). Add an advisory library scan (`exit-code: '0'`, report
  uploaded); gating it would go red with nothing actionable.
- **Per-image registry** — the image list is hand-edited in ~8 homes (Makefile vars and
  smoke/build/push/delete targets, `build-all`/`build-push-all`/`cleanup`, `.PHONY`,
  `build-images.yml` build steps, the `main.yml` paths filter, `smoke-red-test.sh`,
  the docs). Adding dotnet
  missed half of them on the first pass. Replace with `IMAGES := base java go dotnet` plus
  per-image manifest lists, CI calling `make smoke-<img>`.
- **Widen the `check-public-image.sh` scans** — each is a place a credential can sit
  unseen today:
  - content scan only to `find -maxdepth 4` and only `/root`, `/home`, `/etc/skel`,
    `/etc/profile.d`: a deeper file, or one under `/opt`, `/usr/local`, `/srv` or
    `/var`, is never read;
  - git include targets: enumerate every `include`/`includeIf` path and scan it,
    since the probe only sees conditions it happens to satisfy;
  - URL userinfo (`https://user:secret@host`) in `http.proxy` and in file contents
    matches neither the git probe nor the name/token rules.
- **`--volumes-from` a `run-*` container carries `/run/secrets/*`** (pre-existing) —
  any container started with it reads the PAT and passwords. Needs docker access
  (root on the host), so document it (no `run-*` sets a fixed `--name` any more).
- **Four defence-in-depth reader checks have no smoke leg** — the ownership/symlink
  checks on the reader side (`entry.sh` and `.bashrc` before exporting `GNUPGHOME`,
  `.bashrc` before `ssh-add`, `gpg-rt` before running gpg) are not RED-proven, so a
  regression there would stay green; add a leg that plants a foreign or symlinked
  `RT/gnupg` or key for each.
- **Stale `docker-ubuntu.*` secret dirs** after a SIGKILL/OOM of `make run-*` are not
  swept (0700, documented in docs/credentials.md); a sweep of dirs owned by you whose container
  no longer exists would close it.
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
- **GHCR cleanups derive the keep set from references, never a count** — the #344
  commit records the kept set per package as "5 versions" (the tagged index, its child
  manifests, its cosign signature); any attestation, SBOM or other referrer adds
  versions that a count would delete. Each published index now lists an attestation
  manifest that holds the image's SBOM (and BuildKit's provenance): it is a child
  of the index, so deleting it as an untagged version removes the SBOM while the
  index and its signature remain. Keep each kept tag's index, the children it
  lists and everything under its `sha256-<digest>` referrers tag, delete only the
  rest, then run `cosign verify` on each kept tag and read its SBOM back
  (`docker buildx imagetools inspect <ref>@<digest> --format '{{ json .SBOM.SPDX }}'`).
- **`check-public-image.sh` starts 4 unlabelled containers** — its `docker run`
  calls do not go through the smoke's labelled `dr` wrapper, and the smoke's interrupt
  trap cleans up by that label, so an interrupt during the public-image step can leave
  a container behind. Fix: pass the label in through the environment, give the script
  its own `dr` wrapper, then extend `check-smoke-dr` to this file.
- **Remaining raw recipe pastes** — `$(MANIFESTS)` (twice, smoke-image), `$(MODE)`
  (check-dotnet-support), `"$(CURDIR)"` (three lint-image mounts: a `$` or `"` in
  the checkout path expands) and `IMAGE_LABEL=$(IMAGE…)` in the seven `docker build`
  recipes (plus the commented multi-arch scaffold) still reach the shell unquoted.
  Operator-only inputs, not regressions; `_shq` each with a check-env-test case.
- **check-image-wiring models one BuildKit version** — the directive arm of
  `scripts/check-image-wiring.sh` re-implements BuildKit v0.35.2's parser-directive
  rules and its `InvalidDefaultArgInFrom` trigger, and the offline cases in
  `scripts/check-image-wiring-test.sh` pin those verdicts, so they stay green when
  BuildKit changes. BuildKit is pinned nowhere: locally it comes with the docker
  engine, in CI with the `ubuntu-latest` runner image. After either upgrades, run
  `bash scripts/check-image-wiring-test.sh --measure` (local only, needs docker
  buildx) and expect 0 mismatches; a mismatch means the gate or a recorded verdict
  is wrong, and is fixed with a re-measured fixture, never by editing the
  expectation alone. `--measure` sees only the local daemon: the runner's BuildKit
  is never measured (a CI build log with no `InvalidDefaultArgInFrom` line is the
  only evidence it honours the directive). Untested idea: print the daemon's
  BuildKit version next to the recorded one so a drift is visible.
- **Watch: renovate/renovate 45.39.1 PR** — confirm Renovate opens the PR once the
  7-day hold passes. A local lookup was refused by Docker Hub with HTTP 403 on the tags API,
  so the release timestamp could not be read; the hosted app merged #355
  (45.25.0) and #358 (45.25.2) after their holds. Close
  this item when the PR appears.
