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
RENOVATE_VERSION := 45.15.3@sha256:f4c70585410bf5dde200c00985dd518991257dad21d55e455e071269a0fbe726

# Dev-container identity defaults — non-secret, operator-tunable. `?=` lets the
# env / command line override them (e.g. `make USER_UID=1001 build-base`).
ROOT_PWD  ?= Docker!
USER_UID  ?= 1000
USER_GID  ?= 1000
USER_NAME ?= user
USER_PWD  ?= user
USER_EMAIL ?= AndriyKalashnykov@gmail.com

# Registry — GitHub Container Registry. Auth uses a GitHub PAT (GITHUB_PAT) with
# write:packages. REGISTRY_OWNER MUST be lowercase (ghcr requirement).
# `:=` (not `?=`) so an exported IMAGE_REGISTRY in the shell can't silently
# redirect publishes; override on the command line with `make IMAGE_REGISTRY=...`.
IMAGE_REGISTRY := ghcr.io
REGISTRY_OWNER  := andriykalashnykov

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

export DOCKER_BUILDKIT=1

# GPG key files injected into the go image at run time (optional, for signed git).
# Point these at YOUR exported secret key + ownertrust — any name, any path:
#   gpg --export-secret-keys --armor KEYID > secret.key
#   gpg --export-ownertrust                > ownertrust.txt
# Defaults are the owner's dotfiles layout; override per-invocation or via env.
GPG_SECRET_KEY_FILE ?= $(HOME)/projects/dotfiles/gnupg/AndriyKalashnykov-secret-gpg.key
GPG_OWNERTRUST_FILE ?= $(HOME)/projects/dotfiles/gnupg/AndriyKalashnykov-ownertrust-gpg.txt

# Runtime credential injection for the go image (`make run-go`). The image bakes
# NO secrets — the operator's SSH/GPG keys and PAT are mounted/passed at CONTAINER
# START and set up by go/scripts/entry.sh. Each is included only when present on
# the host (so a bare run still works: a fresh SSH key is generated, GPG/PAT
# skipped). Secret VALUES never touch argv: `-e` passes the var NAME (value
# inherited from the env); file secrets are read-only bind mounts.
# Per-file `$(wildcard ...)` guards are load-bearing: mounting a NON-existent host
# path makes Docker create a root-owned empty dir at both ends, so only files that
# actually exist are mounted. Both id_rsa and id_ed25519 are supported.
GO_RUN_CREDS :=
ifneq ($(wildcard $(HOME)/.ssh/id_rsa),)
GO_RUN_CREDS += -v $(HOME)/.ssh/id_rsa:/run/host-ssh/id_rsa:ro
endif
ifneq ($(wildcard $(HOME)/.ssh/id_rsa.pub),)
GO_RUN_CREDS += -v $(HOME)/.ssh/id_rsa.pub:/run/host-ssh/id_rsa.pub:ro
endif
ifneq ($(wildcard $(HOME)/.ssh/id_ed25519),)
GO_RUN_CREDS += -v $(HOME)/.ssh/id_ed25519:/run/host-ssh/id_ed25519:ro
endif
ifneq ($(wildcard $(HOME)/.ssh/id_ed25519.pub),)
GO_RUN_CREDS += -v $(HOME)/.ssh/id_ed25519.pub:/run/host-ssh/id_ed25519.pub:ro
endif
ifneq ($(wildcard $(GPG_SECRET_KEY_FILE)),)
GO_RUN_CREDS += -v $(GPG_SECRET_KEY_FILE):/run/host-gpg/secret.key:ro
endif
ifneq ($(wildcard $(GPG_OWNERTRUST_FILE)),)
GO_RUN_CREDS += -v $(GPG_OWNERTRUST_FILE):/run/host-gpg/ownertrust.txt:ro
endif
ifneq ($(strip $(GITHUB_PAT)),)
GO_RUN_CREDS += -e GITHUB_PAT
endif
ifneq ($(strip $(GPG_PASSPHRASE)),)
GO_RUN_CREDS += -e GPG_PASSPHRASE
endif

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
	@grep -E '[a-zA-Z\.\-]+:.*?@ .*$$' $(MAKEFILE_LIST)| tr -d '#' | awk 'BEGIN {FS = ":.*?@ "}; {printf "\033[32m%-26s\033[0m - %s\n", $$1, $$2}'

#check-env: @ Check that docker is installed
check-env:
	@printf "\xE2\x9C\x94 "
	$(DOCKER_EXISTS)
	@echo ""

#login: @ Log in to GHCR (uses GITHUB_PAT with write:packages)
login: check-env
	@[ -n "$$GITHUB_PAT" ] || { echo "ERROR: GITHUB_PAT (write:packages) is required to log in to $(IMAGE_REGISTRY)"; exit 1; }
	@printf '%s' "$$GITHUB_PAT" | docker login $(IMAGE_REGISTRY) -u $(REGISTRY_OWNER) --password-stdin

#lint: @ Lint Dockerfiles (hadolint) + script +x check + check-dotnet-support fixtures + image wiring (offline)
lint: check-env lint-scripts-exec check-dotnet-support-test check-image-wiring
	@FILES="$$(git ls-files '*Dockerfile')"; \
		N=$$(printf '%s\n' "$$FILES" | grep -c . || true); \
		if [ "$$N" -eq 0 ]; then echo "ERROR: lint found no tracked Dockerfiles"; exit 1; fi; \
		echo "hadolint: checked $$N Dockerfile(s):" $$FILES; \
		docker run --rm --network none -v "$(CURDIR)":/repo:ro -w /repo hadolint/hadolint:$(HADOLINT_VERSION) \
			hadolint --config .hadolint.yaml $$FILES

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
build-base-inline-cache: check-env
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) --build-arg USER_UID=$(USER_UID) --build-arg USER_GID=$(USER_GID) --build-arg USER_NAME=$(USER_NAME) --build-arg USER_PWD=$(USER_PWD) --build-arg ROOT_PWD=$(ROOT_PWD) -t $(IMAGE_INLINE_CACHE_NAME) ./base
	@docker push $(IMAGE_INLINE_CACHE_NAME)

#build-base: @ Build base image
build-base: check-env
	@docker build --build-arg IMAGE_LABEL=$(IMAGE) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) --build-arg USER_UID=$(USER_UID) --build-arg USER_GID=$(USER_GID) --build-arg USER_NAME=$(USER_NAME) --build-arg USER_PWD=$(USER_PWD) --build-arg ROOT_PWD=$(ROOT_PWD) -t $(IMAGE_NAME) ./base

#run-base: @ Run base image
run-base: check-env
	@docker run -it --rm $(IMAGE_NAME) bash

#push-base: @ Push base image to a registry
push-base: login build-base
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
build-java-inline-cache: check-env build-base
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_JAVA) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_JAVA_INLINE_CACHE_NAME) ./java
	@docker push $(IMAGE_JAVA_INLINE_CACHE_NAME)

#build-java: @ Build java dev image
build-java: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_JAVA) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_JAVA_NAME) ./java

#run-java: @ Run java dev image
run-java: check-env
	@docker run -it --rm $(IMAGE_JAVA_NAME) bash

#push-java: @ Push java dev image to a registry
push-java: login build-java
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
build-dotnet-inline-cache: check-env build-base
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_DOTNET) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_DOTNET_INLINE_CACHE_NAME) ./dotnet
	@docker push $(IMAGE_DOTNET_INLINE_CACHE_NAME)

#build-dotnet: @ Build dotnet dev image (supported .NET SDK lines, default = newest)
build-dotnet: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_DOTNET) --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_DOTNET_NAME) ./dotnet

#run-dotnet: @ Run dotnet dev image
run-dotnet: check-env
	@docker run -it --rm $(IMAGE_DOTNET_NAME) bash

#push-dotnet: @ Push dotnet dev image to a registry
push-dotnet: login build-dotnet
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
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_GO) --build-arg USER_EMAIL="$(USER_EMAIL)" --build-arg UBUNTU_VERSION=$(UBUNTU_VERSION) -t $(IMAGE_GO_NAME) ./go

#run-go: @ Run go dev image (DooD socket + runtime-injected SSH/GPG/PAT creds)
run-go: check-env
	@docker run --group-add "$$(stat -c '%g' /var/run/docker.sock)" -v /var/run/docker.sock:/var/run/docker.sock -v "$$(pwd)":/home/user/host_launchdir $(GO_RUN_CREDS) --name docker-ubuntu-go -it --rm $(IMAGE_GO_NAME) bash

#push-go: @ Push go dev image (BLOCKED by default — local-only by policy; set ALLOW_GO_PUSH=1)
push-go: login build-go
	@[ "$$ALLOW_GO_PUSH" = "1" ] || { \
		echo "ERROR: the go image is local-only by project policy — a personal dev"; \
		echo "       container layered on the published base+java, not part of the"; \
		echo "       published set. (It no longer bakes operator credentials; SSH/GPG/PAT"; \
		echo "       are injected at runtime by 'make run-go'.) To override: make push-go ALLOW_GO_PUSH=1"; \
		exit 1; }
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

.PHONY: help check-env login lint actionlint lint-scripts-exec ci renovate-validate smoke-image smoke-base smoke-java smoke-go smoke-dotnet smoke-red check-dotnet-support check-dotnet-support-test check-image-wiring \
	build-base-inline-cache build-base run-base push-base delete-base \
	build-java-inline-cache build-java run-java push-java delete-java \
	build-go run-go push-go delete-go \
	build-dotnet-inline-cache build-dotnet run-dotnet push-dotnet delete-dotnet \
	build-all build-push-all cleanup
