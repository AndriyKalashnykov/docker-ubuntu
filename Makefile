.DEFAULT_GOAL := help

SHELL := /bin/bash

# Only the base-image tag and the host-side lint images are pinned here. Java/Maven/Go/.NET
# and every other in-image tool version are pinned in the per-image .mise.toml files
# (base/.mise.toml, java/.mise.toml, go/.mise.toml, dotnet/.mise.toml) and managed by
# mise + Renovate.
# renovate: datasource=docker depName=ubuntu versioning=ubuntu
UBUNTU_VERSION := 26.04

# Lint/validate tools run as pinned container images (tag@digest; Renovate keeps
# both current), so `make lint`, `make actionlint` and `make renovate-validate` use
# the same versions locally and in CI. They are NOT pinned via mise: this repo's
# .mise.toml files are image manifests installed INTO the images, so host lint
# tools there would ship in every image. `docker run` keeps them out of the images
# and needs no mise bootstrap in CI. All three run with --network none.
# renovate: datasource=docker depName=hadolint/hadolint
HADOLINT_VERSION := v2.16.1@sha256:e34c5043282e5d76212d5aff8e0cf002fb9348d6ccf19bd487b4a4675a16ff6d
# renovate: datasource=docker depName=rhysd/actionlint
ACTIONLINT_VERSION := 1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
# renovate: datasource=docker depName=renovate/renovate
RENOVATE_VERSION := 45.14.1@sha256:31c4c39e707401b3ae8ac0e895040f551bb986c142221de2c472f891a95ce7a7

# Image OS user, built into base and inherited by java/go/dotnet (base records it
# as ENV DEV_USER/DEV_UID/DEV_GID). Non-secret; set via shell env, .env or the
# command line. Match USER_UID to the host uid so forwarded agent sockets work.
# (No password build args: they would be published in `docker history`.)

# --- Runtime identity (applied at CONTAINER START by base/scripts/setup-credentials.sh,
# never baked into an image; the images carry only the placeholder user/user@test.com).
# Set them in a gitignored .env (see .env.example), the shell env, or the command line.
# Precedence: command line > shell env (an EMPTY export counts: it switches the value
# off) > .env > default. The snapshot below keeps an exported value from being
# clobbered by .env; values are escaped so `$`, `#` and quotes survive intact.
#   GIT_USER_NAME / GIT_USER_EMAIL  git author identity     (default: host git config --global)
#   GITHUB_USER                     GitHub login for the PAT (default: host `gh` login)
#   GPG_SIGNING_KEY                 signing key id/fingerprint (default: host git user.signingkey)
#   GPG_SECRET_KEY_FILE / GPG_OWNERTRUST_FILE   FALLBACK for hosts without a gpg-agent:
#                                   an exported key (+ trust) to mount (default: none)
#   TRUST_CONTAINER=1               forward the host's ssh-agent, gpg-agent, ~/.ssh keys and
#                                   `gh` login token into run-* (default: off; see RUN_CREDS)
#   SIGN_COMMITS=1                  sign commits with the container's throwaway SSH key and print
#                                   its public key (only when nothing is forwarded or mounted)
# Secrets (GITHUB_PAT, GPG_PASSPHRASE, USER_PWD, ROOT_PWD) are read from the SHELL ENV
# only, never .env (check-env refuses one there), and reach containers as read-only
# files, never -e.
# _mk_esc keeps `$`, `#` and quotes intact; known limits (caller's own env only):
# a value containing `\#` or a newline, or leading spaces, does not survive.
hash := \#
_mk_esc = $(subst $(hash),\$(hash),$(subst $$,$$$$,$(1)))
RUNTIME_VARS := USER_UID USER_GID USER_NAME GIT_USER_NAME GIT_USER_EMAIL GITHUB_USER GPG_SIGNING_KEY GPG_SECRET_KEY_FILE GPG_OWNERTRUST_FILE TRUST_CONTAINER SIGN_COMMITS GOPRIVATE
$(foreach v,$(RUNTIME_VARS),$(if $(filter environment%,$(origin $(v))),$(eval _SNAP_$(v) := $(call _mk_esc,$(value $(v))))$(eval _SNAPPED_$(v) := 1)))
-include .env
# A secret, a publish switch or a registry selector set in a makefile/.env (any
# assignment form: =, export, override, define, private, $(eval), an include) is
# refused by make itself, judged by where make got the value, not by grepping text.
SECRET_VARS := GITHUB_PAT GPG_PASSPHRASE USER_PWD ROOT_PWD GH_TOKEN GITHUB_TOKEN
_FILE_SET = $(strip $(foreach v,$(1),$(if $(filter file override,$(origin $(v))),$(v))))
ifneq ($(call _FILE_SET,$(SECRET_VARS)),)
$(error $(call _FILE_SET,$(SECRET_VARS)) set in .env or a makefile: secrets come from the shell env only (a .env line clobbers the exported value and puts the secret in a make variable))
endif
ENV_FILE_SELECTORS := $(call _FILE_SET,ALLOW_LOCAL_PUSH ALLOW_GO_PUSH IMAGE_REGISTRY REGISTRY_OWNER)
$(foreach v,$(RUNTIME_VARS),$(if $(_SNAPPED_$(v)),$(eval $(v) := $(call _mk_esc,$(_SNAP_$(v))))))
USER_UID            ?= 1000
USER_GID            ?= 1000
USER_NAME           ?= user
# Defaults come from the HOST's own config (nothing hardcoded); empty if unset there.
GIT_USER_NAME       ?= $(shell git config --global user.name 2>/dev/null)
GIT_USER_EMAIL      ?= $(shell git config --global user.email 2>/dev/null)
GITHUB_USER         ?= $(shell gh config get -h github.com user 2>/dev/null)
GPG_SIGNING_KEY     ?= $(shell git config --global user.signingkey 2>/dev/null)
GPG_SECRET_KEY_FILE ?=
GPG_OWNERTRUST_FILE ?=
TRUST_CONTAINER     ?=
SIGN_COMMITS        ?=
GOPRIVATE           ?= $(if $(GITHUB_USER),github.com/$(GITHUB_USER))
# Identity reaches `docker run` BY NAME (-e VAR), never pasted into the command line,
# so a quote, `$` or backtick in a value can neither break nor run anything. Resolve
# each ONCE into a simple variable first: an exported recursive `$(shell …)` variable
# is re-expanded for every later $(shell) call, which recurses forever.
RUN_EXPORTS := GIT_USER_NAME GIT_USER_EMAIL GITHUB_USER GPG_SIGNING_KEY GOPRIVATE
$(foreach v,$(RUN_EXPORTS),$(if $(filter command%,$(origin $(v))),,$(eval $(v) := $(call _mk_esc,$($(v))))))
export $(RUN_EXPORTS)

# Registry — GitHub Container Registry. Auth uses a GitHub PAT (GITHUB_PAT) with
# write:packages. `:=` (not `?=`) so an exported value in the shell can't silently
# redirect builds/publishes; override on the command line (`make REGISTRY_OWNER=x`).
# REGISTRY_OWNER is the image namespace, DERIVED from the git `origin` remote
# (lowercased, as GHCR requires), so a fork builds and publishes under its own
# namespace. Lenient here; `check-registry` validates it only for the targets that
# need it (build/push/login/run), so `make help`/`lint` work in any checkout.
# The URL is never echoed (it can carry an embedded token).
IMAGE_REGISTRY := ghcr.io
REGISTRY_OWNER := $(shell git remote get-url origin 2>/dev/null \
  | sed -nE 's#^(.*@|https?://([^/@]*@)?|ssh://([^/@]*@)?)?github\.com[:/]([^/]+)/[^/]+$$#\4#p' \
  | tr '[:upper:]' '[:lower:]')
# Login for `make login` (the PAT's account); defaults to GITHUB_USER, then the owner.
REGISTRY_USER ?= $(or $(GITHUB_USER),$(REGISTRY_OWNER))

IMAGE      := docker-ubuntu-base
IMAGE_JAVA := docker-ubuntu-java
IMAGE_GO   := docker-ubuntu-go
IMAGE_DOTNET := docker-ubuntu-dotnet

IMAGE_NAME                   := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE):$(UBUNTU_VERSION)
IMAGE_INLINE_CACHE_NAME      := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE)-cache:$(UBUNTU_VERSION)
IMAGE_JAVA_NAME              := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_JAVA):$(UBUNTU_VERSION)
IMAGE_JAVA_INLINE_CACHE_NAME := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_JAVA)-cache:$(UBUNTU_VERSION)
IMAGE_GO_NAME                := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_GO):$(UBUNTU_VERSION)
IMAGE_DOTNET_NAME              := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_DOTNET):$(UBUNTU_VERSION)
IMAGE_DOTNET_INLINE_CACHE_NAME := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_DOTNET)-cache:$(UBUNTU_VERSION)
# What the variant Dockerfiles build FROM (they carry no owner default).
BASE_IMAGE := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE)

export DOCKER_BUILDKIT=1

# Runtime credentials for EVERY run-* target (base/java/dotnet/go alike), set up in
# the container by base/scripts/setup-credentials.sh on the /dev/shm tmpfs. Nothing
# is baked into an image.
#
# DEFAULT (no TRUST_CONTAINER): identity only (name, email, GitHub login) plus
# whatever you EXPLICITLY exported or configured (GITHUB_PAT, GPG_SECRET_KEY_FILE,
# passwords). SSH uses a throwaway per-container key; commits are unsigned.
#
# TRUST_CONTAINER=1 additionally forwards the HOST's credentials. Private keys stay
# on the host, but ANY process in the container can USE them while it runs:
#   ssh-agent  $SSH_AUTH_SOCK -> /run/host-ssh-agent.sock: every key, for any host;
#              a process can also remove or lock the host agent's keys (ssh-add -D/-x).
#   gpg-agent  `gpgconf --list-dirs agent-extra-socket` -> /run/host-gpg-agent.sock,
#              plus the PUBLIC key of GPG_SIGNING_KEY: signing AND decrypting anything
#              encrypted to a key whose passphrase is cached (or has none). Signing is
#              enabled only after a test signature succeeds at start.
#   ~/.ssh/id_* key files (read-only), used when the agent holds no key.
#   the `gh` login token, when GITHUB_PAT is not exported (repo scope).
# The sockets are reachable when the host uid equals the image user's uid.
# Per-file `$(wildcard ...)` guards are load-bearing: mounting a NON-existent host
# path makes Docker create a root-owned dir.
HOST_GPG_AGENT_SOCK := $(shell gpgconf --list-dirs agent-extra-socket 2>/dev/null)
RUN_CREDS :=
ifeq ($(TRUST_CONTAINER),1)
ifneq ($(and $(SSH_AUTH_SOCK),$(wildcard $(SSH_AUTH_SOCK))),)
RUN_CREDS += -v $(SSH_AUTH_SOCK):/run/host-ssh-agent.sock -e SSH_AUTH_SOCK=/run/host-ssh-agent.sock
endif
RUN_CREDS += $(foreach k,$(wildcard $(addprefix $(HOME)/.ssh/,id_ed25519 id_ed25519.pub id_ecdsa id_ecdsa.pub id_rsa id_rsa.pub)),-v $(k):/run/host-ssh/$(notdir $(k)):ro)
ifneq ($(and $(GPG_SIGNING_KEY),$(HOST_GPG_AGENT_SOCK),$(wildcard $(HOST_GPG_AGENT_SOCK))),)
RUN_CREDS += -v $(HOST_GPG_AGENT_SOCK):/run/host-gpg-agent.sock
endif
endif
# An explicitly configured key file is its own opt-in (used when no agent is forwarded).
ifneq ($(and $(GPG_SECRET_KEY_FILE),$(wildcard $(GPG_SECRET_KEY_FILE))),)
RUN_CREDS += -v $(GPG_SECRET_KEY_FILE):/run/host-gpg/secret.key:ro
endif
ifneq ($(and $(GPG_OWNERTRUST_FILE),$(wildcard $(GPG_OWNERTRUST_FILE))),)
RUN_CREDS += -v $(GPG_OWNERTRUST_FILE):/run/host-gpg/ownertrust.txt:ro
endif
# Identity is not secret, but is passed BY NAME (exported above), never by value.
RUN_CREDS += $(if $(filter 1,$(SIGN_COMMITS)),-e SIGN_COMMITS=1)
RUN_CREDS += $(if $(GIT_USER_NAME),-e GIT_USER_NAME) \
             $(if $(GIT_USER_EMAIL),-e GIT_USER_EMAIL) \
             $(if $(GITHUB_USER),-e GITHUB_USER)

# run-image IMAGE [EXTRA-DOCKER-ARGS]: interactive container with RUN_CREDS. The
# secrets GITHUB_PAT / GPG_PASSPHRASE / USER_PWD / ROOT_PWD (shell env only) are written to files in a
# private (0700) dir on a tmpfs, mounted read-only at /run/secrets/*, and removed
# when the container exits: never -e (that stores the value in `docker inspect`
# and /proc/1/environ), never argv. The files are 0644 inside the 0700 dir so the
# container user can read them whatever its uid.
define run-image
	@set -euo pipefail; \
	sec="$$(mktemp -d -p "$${XDG_RUNTIME_DIR:-/dev/shm}" docker-ubuntu.XXXXXX)"; \
	trap 'rm -rf "$$sec"' EXIT; chmod 700 "$$sec"; m=(); \
	if [ -n "$${GITHUB_PAT:-}" ]; then printf '%s' "$$GITHUB_PAT" > "$$sec/github_pat"; \
	elif [ "$(TRUST_CONTAINER)" = 1 ] && command -v gh >/dev/null 2>&1; then gh auth token > "$$sec/github_pat" 2>/dev/null || rm -f "$$sec/github_pat"; fi; \
	if [ -s "$$sec/github_pat" ]; then chmod 644 "$$sec/github_pat"; m+=(-v "$$sec/github_pat:/run/secrets/github_pat:ro"); fi; \
	if [ -n "$${GPG_PASSPHRASE:-}" ]; then printf '%s' "$$GPG_PASSPHRASE" > "$$sec/gpg_passphrase"; chmod 644 "$$sec/gpg_passphrase"; m+=(-v "$$sec/gpg_passphrase:/run/secrets/gpg_passphrase:ro"); fi; \
	if [ -n "$${USER_PWD:-}" ]; then printf '%s' "$$USER_PWD" > "$$sec/user_password"; chmod 644 "$$sec/user_password"; m+=(-v "$$sec/user_password:/run/secrets/user_password:ro"); fi; \
	if [ -n "$${ROOT_PWD:-}" ]; then printf '%s' "$$ROOT_PWD" > "$$sec/root_password"; chmod 644 "$$sec/root_password"; m+=(-v "$$sec/root_password:/run/secrets/root_password:ro"); fi; \
	if [ "$(TRUST_CONTAINER)" = 1 ] && [ -n "$${GPG_SIGNING_KEY:-}" ] && [ -S "$(HOST_GPG_AGENT_SOCK)" ]; then \
		if gpg --export --armor -- "$$GPG_SIGNING_KEY" > "$$sec/public.key" 2>/dev/null && [ -s "$$sec/public.key" ]; then \
			chmod 644 "$$sec/public.key"; m+=(-v "$$sec/public.key:/run/host-gpg/public.key:ro" -e GPG_SIGNING_KEY); \
		else echo "run: GPG_SIGNING_KEY not found in the host keyring; signing stays off" >&2; fi; \
	fi; \
	if [ "$(TRUST_CONTAINER)" != 1 ]; then echo "run: host ssh/gpg agents, ~/.ssh keys and the gh token are NOT forwarded (TRUST_CONTAINER=1 forwards them; see README)$(if $(findstring docker.sock,$(2)); the Docker socket is mounted, which still gives this container root on the host)" >&2; fi; \
	$(if $(and $(SIGN_COMMITS),$(filter-out 1,$(SIGN_COMMITS))),echo "run: SIGN_COMMITS is set but not 1; ignored (only exactly 1 enables it)" >&2;) \
	docker run -it --rm $(RUN_CREDS) "$${m[@]}" $(2) $(1) bash
endef

# make sure docker is installed
DOCKER_EXISTS := @printf "docker"
DOCKER_WHICH  := $(shell which docker)
ifeq ($(strip $(DOCKER_WHICH)),)
	DOCKER_EXISTS := @echo "ERROR: docker not found. See: https://docs.docker.com/get-docker/" && exit 1
endif

#help: @ List available tasks on this project
help:
	@echo "Usage: make COMMAND"
	@echo
	@echo "Commands :"
	@echo
	@grep -E '[a-zA-Z\.\-]+:.*?@ .*$$' $(firstword $(MAKEFILE_LIST)) | tr -d '#' | awk 'BEGIN {FS = ":.*?@ "}; {printf "\033[32m%-26s\033[0m - %s\n", $$1, $$2}'

#check-env: @ Check that docker is installed and that .env/.env.example set no secret
check-env:
	@printf "\xE2\x9C\x94 "
	$(DOCKER_EXISTS)
	@echo ""
	@for f in .env .env.example; do \
		[ -f "$$f" ] || continue; \
		if grep -nE '^[[:space:]]*([^#=]*:[[:space:]]*)?((export|override|private|define)[[:space:]]+)*(GITHUB_PAT|GPG_PASSPHRASE|USER_PWD|ROOT_PWD|GH_TOKEN|GITHUB_TOKEN)([[:space:]]*(:{1,3}|[?+!])?=|[[:space:]]*$$)' "$$f" >/dev/null; then \
			echo "ERROR: $$f sets a secret (GITHUB_PAT, GPG_PASSPHRASE, USER_PWD, ROOT_PWD, GH_TOKEN or GITHUB_TOKEN): secrets come from the shell env only (a .env line clobbers the exported value and puts the secret in a make variable)"; exit 1; \
		fi; \
	done

#check-registry: @ Fail unless the registry owner (derived from the origin remote) is usable
check-registry:
	@[ -z "$(filter IMAGE_REGISTRY REGISTRY_OWNER,$(ENV_FILE_SELECTORS))" ] || { echo "ERROR: $(filter IMAGE_REGISTRY REGISTRY_OWNER,$(ENV_FILE_SELECTORS)) set in .env: the registry is chosen on the command line only (make <target> REGISTRY_OWNER=...)"; exit 1; }
	@[ -n "$(REGISTRY_OWNER)" ] || { echo "ERROR: REGISTRY_OWNER is empty: no GitHub 'origin' remote to derive it from. Pass it: make <target> REGISTRY_OWNER=<github-owner>"; exit 1; }
	@[[ "$(REGISTRY_OWNER)" =~ ^[a-z0-9][a-z0-9-]*$$ ]] || { echo "ERROR: REGISTRY_OWNER '$(REGISTRY_OWNER)' is not a valid lowercase GHCR namespace"; exit 1; }

#login: @ Log in to GHCR (needs GITHUB_PAT with write:packages, exported in the shell)
login: check-env check-registry
	@[ -n "$(REGISTRY_USER)" ] || { echo "ERROR: set GITHUB_USER (or REGISTRY_USER) to the token's GitHub login"; exit 1; }
	@# No `gh auth token` fallback: that token has no write:packages, and logging in with it
	@# would replace a working GHCR credential in ~/.docker/config.json. Piped, never argv.
	@[ -n "$${GITHUB_PAT:-}" ] || { echo "ERROR: export GITHUB_PAT (a PAT with write:packages) to log in to $(IMAGE_REGISTRY)"; exit 1; }
	@printf '%s' "$$GITHUB_PAT" | docker login $(IMAGE_REGISTRY) -u "$(REGISTRY_USER)" --password-stdin

#lint: @ Lint Dockerfiles (hadolint) + script +x check + check-dotnet-support fixtures + image wiring (offline)
lint: check-env lint-scripts-exec check-env-test check-dotnet-support-test check-image-wiring
	@FILES="$$(git ls-files '*Dockerfile')"; \
		N=$$(printf '%s\n' "$$FILES" | grep -c . || true); \
		if [ "$$N" -eq 0 ]; then echo "ERROR: lint found no tracked Dockerfiles"; exit 1; fi; \
		echo "hadolint: checked $$N Dockerfile(s):" $$FILES; \
		docker run --rm --network none -v "$(CURDIR)":/repo:ro -w /repo hadolint/hadolint:$(HADOLINT_VERSION) \
			hadolint --config .hadolint.yaml $$FILES

#check-env-test: @ RED-prove the .env controls (secrets, publish switches, registry selectors, help)
check-env-test:
	@scripts/check-env-test.sh

#actionlint: @ Lint GitHub Actions workflows (actionlint + bundled shellcheck)
actionlint: check-env
	@docker run --rm --network none -v "$(CURDIR)":/repo:ro -w /repo rhysd/actionlint:$(ACTIONLINT_VERSION) -color

#lint-scripts-exec: @ Fail if any committed shell script lacks the +x bit
lint-scripts-exec:
	@LIST="$$(git ls-files -s -- '*.sh')"; \
		N=$$(printf '%s\n' "$$LIST" | grep -c . || true); \
		if [ "$$N" -eq 0 ]; then echo "ERROR: lint-scripts-exec found no tracked *.sh files"; exit 1; fi; \
		NONEXEC="$$(printf '%s\n' "$$LIST" | awk '$$1 != "100755" {print $$4}')"; \
		if [ -n "$$NONEXEC" ]; then \
			echo "ERROR: committed shell scripts without git mode 100755 (run: git update-index --chmod=+x <file>):"; \
			echo "$$NONEXEC" | sed 's/^/  /'; exit 1; \
		fi; \
		echo "lint-scripts-exec: checked $$N tracked script(s), all mode 100755"

#ci: @ Run local CI checks (lints + renovate config + build and smoke base/java/go/dotnet; not the online check-dotnet-support)
ci: lint actionlint renovate-validate smoke-base smoke-java smoke-go smoke-dotnet

#renovate-validate: @ Validate renovate.json against the Renovate schema (pinned image)
renovate-validate: check-env
	@docker run --rm --network none -v "$(CURDIR)":/repo:ro -w /repo --entrypoint renovate-config-validator \
		renovate/renovate:$(RENOVATE_VERSION) --strict

#smoke-image: @ Smoke-test an already-built image (IMG=... MANIFESTS=...)
smoke-image: check-env
	@if [ -z "$(IMG)" ] || [ -z "$(MANIFESTS)" ]; then \
		echo 'usage: make smoke-image IMG=<image> MANIFESTS="base/.mise.toml [java/.mise.toml]"'; exit 2; fi
	@./scripts/smoke-image.sh "$(IMG)" $(MANIFESTS)

#smoke-base: @ Run every base mise tool inside the built base image and check its pinned version
smoke-base: build-base
	@$(MAKE) --no-print-directory smoke-image IMG=$(IMAGE_NAME) MANIFESTS="base/.mise.toml"

#smoke-java: @ Same check for the java image (base + java tools)
smoke-java: build-java
	@$(MAKE) --no-print-directory smoke-image IMG=$(IMAGE_JAVA_NAME) MANIFESTS="base/.mise.toml java/.mise.toml"

#smoke-go: @ Same check for the go image (base + go tools)
smoke-go: build-go
	@$(MAKE) --no-print-directory smoke-image IMG=$(IMAGE_GO_NAME) MANIFESTS="base/.mise.toml go/.mise.toml"

#smoke-dotnet: @ Same check for the dotnet image (base + every pinned .NET SDK + default = newest)
smoke-dotnet: build-dotnet
	@$(MAKE) --no-print-directory smoke-image IMG=$(IMAGE_DOTNET_NAME) MANIFESTS="base/.mise.toml dotnet/.mise.toml"

#check-dotnet-support: @ Fail when the pinned .NET lines differ from Microsoft's supported set (MODE=--pr: new GA line only warns)
check-dotnet-support:
	@./scripts/check-dotnet-support.sh $(MODE)

#check-image-wiring: @ Fail if an image dir (*/.mise.toml) lacks its smoke-DIR target (in ci), CI smoke step or images paths-filter entry (part of lint)
check-image-wiring:
	@./scripts/check-image-wiring.sh

#check-dotnet-support-test: @ Offline fixture tests for check-dotnet-support (every pass/fail arm; part of lint)
check-dotnet-support-test:
	@./scripts/check-dotnet-support-test.sh

#smoke-red: @ RED-prove the smoke check on throwaway broken images (needs base + java + dotnet built)
smoke-red: check-env
	@./scripts/smoke-red-test.sh $(IMAGE_NAME) $(IMAGE_JAVA_NAME) $(IMAGE_DOTNET_NAME)

# --- Multi-arch (arm64): PREPARED but DISABLED — builds are amd64-only for now ---
# The images are arm64-ready: no arch-specific assets remain (gcloud removed,
# every mise tool has verified arm64 builds, rar→unrar), and a linux/arm64 base
# build has been confirmed to succeed. To enable arm64 later, build with buildx
# and push a manifest list (multi-arch images cannot be `docker load`ed locally):
#
#   docker buildx build --platform linux/amd64,linux/arm64 \
#     --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) --build-arg IMAGE_LABEL=$(IMAGE) \
#     --push -t $(IMAGE_NAME) ./base
#
# CI would also need: a QEMU setup or native arm64 runners, and multi-arch-aware
# cosign signing + SBOM (sign/scan the index digest). Until then: amd64 only.
# PLATFORMS ?= linux/amd64
# ---------------------------------------------------------------------------------

#build-base-inline-cache: @ Build remote cache for the base image
build-base-inline-cache: check-local-push check-env check-registry login
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) --build-arg USER_UID=$(USER_UID) --build-arg USER_GID=$(USER_GID) --build-arg USER_NAME=$(USER_NAME) -t $(IMAGE_INLINE_CACHE_NAME) ./base
	@./scripts/check-public-image.sh --secrets $(IMAGE_INLINE_CACHE_NAME)
	@docker push $(IMAGE_INLINE_CACHE_NAME)

#build-base: @ Build base image
build-base: check-env check-registry
	@docker build --build-arg IMAGE_LABEL=$(IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) --build-arg USER_UID=$(USER_UID) --build-arg USER_GID=$(USER_GID) --build-arg USER_NAME=$(USER_NAME) -t $(IMAGE_NAME) ./base

#run-base: @ Run base image
run-base: check-env check-registry
	$(call run-image,$(IMAGE_NAME))

#push-base: @ Push base image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-base: check-local-push login build-base
	@./scripts/check-public-image.sh --secrets $(IMAGE_NAME)
	@docker push $(IMAGE_NAME)

IMAGE_CMD := docker images --filter=reference=$(IMAGE_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_ID  := $(shell $(IMAGE_CMD))
IMAGE_CNT := $(shell $(IMAGE_CMD) | wc -l)

IMAGE_CACHE_CMD := docker images --filter=reference=$(IMAGE_INLINE_CACHE_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_CACHE_ID  := $(shell $(IMAGE_CACHE_CMD))
IMAGE_CACHE_CNT := $(shell $(IMAGE_CACHE_CMD) | wc -l)

IMAGE_LAYER_CMD := docker images -q --filter label=$(IMAGE)
IMAGE_LAYER_CNT := $(shell $(IMAGE_LAYER_CMD) | wc -l)

#delete-base: @ Delete base image locally
delete-base: check-env

ifeq ($(shell test $(IMAGE_CNT) -gt 0; echo $$?),0)
# remove image
	docker rmi -f $(IMAGE_ID)
endif

ifeq ($(shell test $(IMAGE_LAYER_CNT) -gt 0; echo $$?),0)
# remove image layers
	@docker rmi -f $$($(IMAGE_LAYER_CMD))
endif

ifeq ($(shell test $(IMAGE_CACHE_CNT) -gt 0; echo $$?),0)
# remove image inline cache
	docker rmi -f $(IMAGE_CACHE_ID)
endif


#build-java-inline-cache: @ Build remote cache for the java dev image
build-java-inline-cache: check-local-push check-env build-base login
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_JAVA) --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_JAVA_INLINE_CACHE_NAME) ./java
	@./scripts/check-public-image.sh --secrets $(IMAGE_JAVA_INLINE_CACHE_NAME)
	@docker push $(IMAGE_JAVA_INLINE_CACHE_NAME)

#build-java: @ Build java dev image
build-java: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_JAVA) --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_JAVA_NAME) ./java

#run-java: @ Run java dev image
run-java: check-env check-registry
	$(call run-image,$(IMAGE_JAVA_NAME))

#push-java: @ Push java dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-java: check-local-push login build-java
	@./scripts/check-public-image.sh --secrets $(IMAGE_JAVA_NAME)
	@docker push $(IMAGE_JAVA_NAME)

IMAGE_JAVA_CMD := docker images --filter=reference=$(IMAGE_JAVA_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_JAVA_ID  := $(shell $(IMAGE_JAVA_CMD))
IMAGE_JAVA_CNT := $(shell $(IMAGE_JAVA_CMD) | wc -l)

IMAGE_JAVA_CACHE_CMD := docker images --filter=reference=$(IMAGE_JAVA_INLINE_CACHE_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_JAVA_CACHE_ID  := $(shell $(IMAGE_JAVA_CACHE_CMD))
IMAGE_JAVA_CACHE_CNT := $(shell $(IMAGE_JAVA_CACHE_CMD) | wc -l)

IMAGE_JAVA_LAYER_CMD := docker images -q --filter label=$(IMAGE_JAVA)
IMAGE_JAVA_LAYER_CNT := $(shell $(IMAGE_JAVA_LAYER_CMD) | wc -l)

#delete-java: @ Delete java dev image locally
delete-java: check-env

ifeq ($(shell test $(IMAGE_JAVA_CNT) -gt 0; echo $$?),0)
# remove image
	docker rmi -f $(IMAGE_JAVA_ID)
endif

ifeq ($(shell test $(IMAGE_JAVA_LAYER_CNT) -gt 0; echo $$?),0)
# remove image layers
	@docker rmi -f $$($(IMAGE_JAVA_LAYER_CMD))
endif

ifeq ($(shell test $(IMAGE_JAVA_CACHE_CNT) -gt 0; echo $$?),0)
# remove image inline cache
	docker rmi -f $(IMAGE_JAVA_CACHE_ID)
endif

#build-dotnet-inline-cache: @ Build remote cache for the dotnet dev image
build-dotnet-inline-cache: check-local-push check-env build-base login
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_DOTNET) --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_DOTNET_INLINE_CACHE_NAME) ./dotnet
	@./scripts/check-public-image.sh --secrets $(IMAGE_DOTNET_INLINE_CACHE_NAME)
	@docker push $(IMAGE_DOTNET_INLINE_CACHE_NAME)

#build-dotnet: @ Build dotnet dev image (supported .NET SDK lines, default = newest)
build-dotnet: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_DOTNET) --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_DOTNET_NAME) ./dotnet

#run-dotnet: @ Run dotnet dev image
run-dotnet: check-env check-registry
	$(call run-image,$(IMAGE_DOTNET_NAME))

#push-dotnet: @ Push dotnet dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-dotnet: check-local-push login build-dotnet
	@./scripts/check-public-image.sh --secrets $(IMAGE_DOTNET_NAME)
	@docker push $(IMAGE_DOTNET_NAME)

IMAGE_DOTNET_CMD := docker images --filter=reference=$(IMAGE_DOTNET_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_DOTNET_ID  := $(shell $(IMAGE_DOTNET_CMD))
IMAGE_DOTNET_CNT := $(shell $(IMAGE_DOTNET_CMD) | wc -l)

IMAGE_DOTNET_CACHE_CMD := docker images --filter=reference=$(IMAGE_DOTNET_INLINE_CACHE_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_DOTNET_CACHE_ID  := $(shell $(IMAGE_DOTNET_CACHE_CMD))
IMAGE_DOTNET_CACHE_CNT := $(shell $(IMAGE_DOTNET_CACHE_CMD) | wc -l)

IMAGE_DOTNET_LAYER_CMD := docker images -q --filter label=$(IMAGE_DOTNET)
IMAGE_DOTNET_LAYER_CNT := $(shell $(IMAGE_DOTNET_LAYER_CMD) | wc -l)

#delete-dotnet: @ Delete dotnet dev image locally
delete-dotnet: check-env

ifeq ($(shell test $(IMAGE_DOTNET_CNT) -gt 0; echo $$?),0)
# remove image
	docker rmi -f $(IMAGE_DOTNET_ID)
endif

ifeq ($(shell test $(IMAGE_DOTNET_LAYER_CNT) -gt 0; echo $$?),0)
# remove image layers
	@docker rmi -f $$($(IMAGE_DOTNET_LAYER_CMD))
endif

ifeq ($(shell test $(IMAGE_DOTNET_CACHE_CNT) -gt 0; echo $$?),0)
# remove image inline cache
	docker rmi -f $(IMAGE_DOTNET_CACHE_ID)
endif

CNT_TAG_CMD     := docker images | grep '<none>' | awk '{print $$3}'
CNT_TAG         := $(shell $(CNT_TAG_CMD) | wc -l)

CNT_EXITED_CMD  := docker ps -qa --no-trunc --filter 'status=exited'
CNT_EXITED      := $(shell $(CNT_EXITED_CMD) | wc -l)

CNT_NETWORK_CMD := docker network ls | awk '$$3 == "bridge" && $$2 != "bridge" { print $$1 }'
CNT_NETWORK     := $(shell $(CNT_NETWORK_CMD) | wc -l)

CNT_DANGLING_CMD := docker volume ls -qf dangling=true
CNT_DANGLING     := $(shell $(CNT_DANGLING_CMD) | wc -l)


#build-go: @ Build go dev image (no secrets — image is credential-free)
build-go: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_GO) --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_GO_NAME) ./go

#run-go: @ Run go dev image (DooD socket + cwd mount + the same runtime credentials as every run-*)
run-go: check-env check-registry
	$(call run-image,$(IMAGE_GO_NAME),--group-add "$$(stat -c '%g' /var/run/docker.sock)" -v /var/run/docker.sock:/var/run/docker.sock -v "$$(pwd)":/home/$$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $(IMAGE_GO_NAME) | sed -n 's/^DEV_USER=//p')/host_launchdir $(if $(GOPRIVATE),-e GOPRIVATE) --name docker-ubuntu-go)

#push-go: @ Push go dev image (BLOCKED by default — local-only by policy; set ALLOW_GO_PUSH=1)
push-go: check-go-push login build-go
	@./scripts/check-public-image.sh --secrets $(IMAGE_GO_NAME)
	@docker push $(IMAGE_GO_NAME)

IMAGE_GO_CMD := docker images --filter=reference=$(IMAGE_GO_NAME) --format "{{.ID}}" | awk '{print $$1}'
IMAGE_GO_ID  := $(shell $(IMAGE_GO_CMD))
IMAGE_GO_CNT := $(shell $(IMAGE_GO_CMD) | wc -l)

IMAGE_GO_LAYER_CMD := docker images -q --filter label=$(IMAGE_GO)
IMAGE_GO_LAYER_CNT := $(shell $(IMAGE_GO_LAYER_CMD) | wc -l)

#delete-go: @ Delete go dev image locally
delete-go: check-env

ifeq ($(shell test $(IMAGE_GO_CNT) -gt 0; echo $$?),0)
# remove image
	docker rmi -f $(IMAGE_GO_ID)
endif

ifeq ($(shell test $(IMAGE_GO_LAYER_CNT) -gt 0; echo $$?),0)
# remove image layers
	@docker rmi -f $$($(IMAGE_GO_LAYER_CMD))
endif

#build-all: @ Build base + go + java + dotnet images
build-all: check-env build-base build-go build-java build-dotnet

#check-go-push: @ Refuse pushing the go image unless ALLOW_GO_PUSH=1 (go is local-only by policy)
check-go-push:
	@[ -z "$(filter ALLOW_GO_PUSH,$(ENV_FILE_SELECTORS))" ] || { echo "ERROR: ALLOW_GO_PUSH is set in .env; pass it on the command line (make push-go ALLOW_GO_PUSH=1)"; exit 1; }
	@[ "$${ALLOW_GO_PUSH:-}" = "1" ] || { \
		echo "ERROR: the go image is local-only by project policy (a personal dev container,"; \
		echo "       not part of the published set). To override: make push-go ALLOW_GO_PUSH=1"; \
		exit 1; }

#check-local-push: @ Refuse a local publish unless ALLOW_LOCAL_PUSH=1 (CI is the publishing path)
check-local-push:
	@[ -z "$(filter ALLOW_LOCAL_PUSH,$(ENV_FILE_SELECTORS))" ] || { echo "ERROR: ALLOW_LOCAL_PUSH is set in .env; pass it on the command line (make push-base ALLOW_LOCAL_PUSH=1)"; exit 1; }
	@[ "$${ALLOW_LOCAL_PUSH:-}" = "1" ] || { \
		echo "ERROR: base/java/dotnet are published by CI (main.yml), which builds them with the"; \
		echo "       placeholder identity and gates them. A local push is blocked by default;"; \
		echo "       override with ALLOW_LOCAL_PUSH=1 (the image must still pass check-public-image)."; \
		exit 1; }

#build-push-all: @ Build and push the publishable images (base + java + dotnet; go is local-only)
build-push-all: check-env build-base-inline-cache build-base push-base build-java-inline-cache build-java push-java build-dotnet-inline-cache build-dotnet push-dotnet

#cleanup: @ Cleanup docker images, containers, volumes, networks, build cache
cleanup: delete-go delete-dotnet delete-java delete-base

ifeq ($(shell test $(CNT_TAG) -gt 0; echo $$?),0)
# remove tagged <none>
	@docker rmi -f $$($(CNT_TAG_CMD))
endif

ifeq ($(shell test $(CNT_EXITED) -gt 0; echo $$?),0)
# remove docker containers exited
	@docker rm $$($(CNT_EXITED_CMD))
endif

ifeq ($(shell test $(CNT_NETWORK) -gt 0; echo $$?),0)
# remove networks
	@docker network rm -q $$($(CNT_NETWORK_CMD))
endif

ifeq ($(shell test $(CNT_DANGLING) -gt 0; echo $$?),0)
# remove volumes
	@docker volume rm $$($(CNT_DANGLING_CMD))
endif

	@docker builder prune -af

.PHONY: help check-env check-registry check-local-push check-go-push login lint actionlint lint-scripts-exec check-env-test ci renovate-validate smoke-image smoke-base smoke-java smoke-go smoke-dotnet smoke-red check-dotnet-support check-dotnet-support-test check-image-wiring \
	build-base-inline-cache build-base run-base push-base delete-base \
	build-java-inline-cache build-java run-java push-java delete-java \
	build-go run-go push-go delete-go \
	build-dotnet-inline-cache build-dotnet run-dotnet push-dotnet delete-dotnet \
	build-all build-push-all cleanup
