.DEFAULT_GOAL := help

SHELL := /bin/bash
# A command-line value is DATA, byte-exact: every command-line variable (also one
# passed through MAKEFLAGS) becomes a simple variable holding its raw text, before
# anything else runs. As make leaves it, it is RECURSIVE and EXPORTED, so make 4.4
# re-expanded it for every $(shell) below: `make help 'X=$(shell cmd)'` ran cmd ~14
# times at parse time, and `WORKSPACE="$PWD"` in a directory named `$(shell ...)` ran
# it (measured). $(value) reads the text unexpanded; `override` is needed to replace a
# command-line variable, so their $(origin) is `override` from here on: the original
# list is kept in _CMDLINE_VARS for the checks that need it. The values still reach a
# sub-make (MAKEFLAGS escapes them) and stay raw there too.
_CMDLINE_VARS := $(strip $(foreach v,$(.VARIABLES),$(if $(filter command line,$(origin $(v))),$(v))))
$(foreach v,$(_CMDLINE_VARS),$(eval override $(v) := $$(value $(v))))
# make exports a command-line variable to recipes (check-local-push reads
# $ALLOW_LOCAL_PUSH from its environment); the override above drops that, so restore
# it. Exporting a SIMPLE variable re-expands nothing.
$(foreach v,$(_CMDLINE_VARS),$(eval export $(v)))
# The directory of THIS Makefile: .env and scripts/env-load.sh are found here, not in
# the caller's cwd. Read before anything else (MAKEFILE_LIST grows with every include).
ROOT := $(dir $(lastword $(MAKEFILE_LIST)))
# MAKEFILES (environment) makes make read the named makefiles BEFORE this one: make
# code from the environment (`override IMAGE_REGISTRY := ...` redirected `make login`,
# measured). Their code has already run when this line is parsed, so it can only be
# refused, not contained (a file that also `undefine`s MAKEFILES is not caught).
ifneq ($(strip $(MAKEFILES))$(filter override,$(origin MAKEFILES)),)
$(error MAKEFILES is set ($(MAKEFILES)): refusing to load make code from the environment or command line; unset MAKEFILES)
endif
# Shell start-up hooks from the caller's environment must not run inside any
# $(shell …) or recipe (bash sources BASH_ENV for every non-interactive shell).
unexport BASH_ENV ENV CDPATH
# `make -e` (also MAKEFLAGS=e, --environment-overrides) lets the environment override
# every `:=` below, including the registry selectors. Refused outright.
ifneq ($(findstring e,$(firstword -$(MAKEFLAGS))),)
$(error make -e / --environment-overrides is not supported: it lets the environment override IMAGE_REGISTRY, REGISTRY_OWNER and every other setting; run make without it (and without e in MAKEFLAGS))
endif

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
# and needs no mise bootstrap in CI. All three run with --network none and
# --pull never, after scripts/docker-pull-retry.sh has made the image local (bounded
# retry, no retry on "not found"/"manifest unknown"; no pull when the pinned image is
# already present), so `docker run` itself can never start an unretried pull.
#
# Tracked name versus pulled registry: each depName stays the Docker Hub name, while
# the *_IMAGE refs pull the SAME tag@digest from a registry that does not need a
# Docker Hub login (anonymous CI pulls from Docker Hub were refused on 2026-12-16).
# hadolint and renovate pull their publishers' own GHCR copies, actionlint (no
# first-party copy outside Docker Hub) pulls Google's Docker Hub mirror. Why not
# move the depName too: Renovate (45.25.2, measured) gets release timestamps from
# Docker Hub but none from ghcr.io or mirror.gcr.io, so under the inherited
# minimumReleaseAgeBehaviour=timestamp-required every held update (renovate.json's
# 7-day renovate/renovate rule, the 3-day major rule) would stay pending for ever.
# The digests were measured identical on both registries; if a later tag is not on
# the pulled registry, or differs there, the pull fails and the lint goes red.
# mirror.gcr.io holds only the tags it has cached (11 of actionlint's 41 Docker Hub
# tags on 2026-12-16) and answers an uncached tag with "429 Too Many Requests", not
# 404: on an actionlint bump PR a 429 means "not mirrored yet", not a rate limit.
# renovate: datasource=docker depName=hadolint/hadolint
HADOLINT_VERSION := v2.17.0@sha256:fcfb13bca1f605f3eb57d6afe57feb3451d1d4cbdfee1d3bdeeb3e7275b0f569
HADOLINT_IMAGE := ghcr.io/hadolint/hadolint:$(HADOLINT_VERSION)
# renovate: datasource=docker depName=rhysd/actionlint
ACTIONLINT_VERSION := 1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
ACTIONLINT_IMAGE := mirror.gcr.io/rhysd/actionlint:$(ACTIONLINT_VERSION)
# renovate: datasource=docker depName=renovate/renovate
RENOVATE_VERSION := 45.30.3@sha256:5dacf9cbea381b9861468c9f23198b7067ceef6d15e74c1667f7120b7ec5751f
RENOVATE_IMAGE := ghcr.io/renovatebot/renovate:$(RENOVATE_VERSION)

# Image OS user, built into base and inherited by java/go/dotnet (base records it
# as ENV DEV_USER/DEV_UID/DEV_GID). Non-secret; set via shell env, .env or the
# command line. Match USER_UID to the host uid so forwarded agent sockets work.
# (No password build args: they would be published in `docker history`.)

# --- Runtime identity (applied at CONTAINER START by base/scripts/setup-credentials.sh,
# never baked into an image; the images carry only the placeholder user/user@test.com).
# Set them in a gitignored .env (see .env.example; only the ENV_FILE_VARS keys), the
# shell env, or the command line. Precedence: command line > shell env (an EMPTY
# export counts: it switches the value off) > .env > default.
#   GIT_USER_NAME / GIT_USER_EMAIL  git author identity     (default: host git config --global)
#   GITHUB_USER                     GitHub login for the PAT (default: host `gh` login)
#   GPG_SIGNING_KEY                 signing key id/fingerprint (default: host git user.signingkey)
#   SIGN_COMMITS=1                  sign commits with the container's throwaway SSH key and print
#                                   its public key (only when nothing is forwarded or mounted)
# Shell export or command line ONLY (refused in .env):
#   GPG_SECRET_KEY_FILE / GPG_OWNERTRUST_FILE   FALLBACK for hosts without a gpg-agent:
#                                   an exported key (+ trust) to mount (default: none)
#   TRUST_CONTAINER=1               forward the host's ssh-agent, gpg-agent, ~/.ssh keys and
#                                   `gh` login token into run-* (default: off; see RUN_CREDS)
#   Containers inside run-* (every image; each only for exactly 1; see OPTIN_VARS,
#   README "Containers inside a dev container (Docker and podman)" and docs/containers.md):
#   DOCKER_SOCKET=1  [DOCKER_SOCKET_PATH]  mount the host Docker socket: root on the host
#   PODMAN_SOCKET=1  [PODMAN_SOCKET_PATH]  forward the host's rootless podman socket: your
#                                   host account (it can mount your home), and so root
#                                   on the host the next time you use sudo or docker
#   DOCKER_NESTED=1  [DOCKERD_WAIT_SECONDS]  dockerd inside (--privileged): root on the host
#   PODMAN_NESTED=1                 podman containers inside (CAP_SYS_ADMIN, no seccomp,
#                                   AppArmor or /proc masking): root on the host
# Secrets (SECRET_VARS) are read from the SHELL ENV only and reach containers as
# read-only files, never -e. make refuses one set in a makefile or on the command line
# (argv is visible in `ps`), judged by $(origin), and env-load.sh refuses one in .env.
SECRET_VARS := GITHUB_PAT GPG_PASSPHRASE USER_PWD ROOT_PWD GH_TOKEN GITHUB_TOKEN
_NOT_FROM_ENV = $(strip $(foreach v,$(1),$(if $(filter file override command%,$(origin $(v))),$(v))))
ifneq ($(call _NOT_FROM_ENV,$(SECRET_VARS)),)
$(error $(call _NOT_FROM_ENV,$(SECRET_VARS)) set in a makefile or on the make command line: secrets come from the shell env only (export it in the shell instead))
endif

# .env is DATA, never make code: an included .env could set target-specific or
# pattern variables, exports and rules that no $(origin) guard sees. scripts/env-load.sh
# validates EVERY line first (grammar, allowed key, per-key value class) and prints
# nothing unless the whole file is valid. ENV_SPEC is the single list of what it
# knows: KEY:class for the keys .env may set, and a refusal class (with its reason)
# for the keys that must never come from a file. Any other key is refused.
ENV_FILE_VARS := USER_UID:uint USER_GID:uint USER_NAME:user GITHUB_USER:login REGISTRY_USER:login \
                 SIGN_COMMITS:one GOPRIVATE:goprivate GIT_USER_NAME:text GIT_USER_EMAIL:text GPG_SIGNING_KEY:text
SHELL_ONLY_VARS := TRUST_CONTAINER GPG_SECRET_KEY_FILE GPG_OWNERTRUST_FILE \
                   DOCKER_SOCKET DOCKER_SOCKET_PATH DOCKER_NESTED PODMAN_SOCKET PODMAN_SOCKET_PATH PODMAN_NESTED \
                   DOCKERD_WAIT_SECONDS WORKSPACE
ENV_SPEC := $(ENV_FILE_VARS) $(addsuffix :shell,$(SHELL_ONLY_VARS) ALLOW_LOCAL_PUSH) \
            $(addsuffix :cmdline,IMAGE_REGISTRY REGISTRY_OWNER) $(addsuffix :secret,$(SECRET_VARS))
ENV_FILE_KEYS := $(foreach s,$(ENV_FILE_VARS),$(firstword $(subst :, ,$(s))))
RUNTIME_VARS := $(ENV_FILE_KEYS) $(SHELL_ONLY_VARS)
space := $() $()
_US := $(shell printf '\037')
_RS := $(shell printf '\036')
_SP := $(shell printf '\035')
ifneq ($(wildcard $(ROOT).env),)
_env_raw := $(shell bash '$(ROOT)scripts/env-load.sh' '$(ROOT).env' $(ENV_SPEC))
# .SHELLSTATUS is GNU make >= 4.2; older makes leave it empty (the loader's verdict
# would be unreadable, so refuse instead of guessing).
ifeq ($(.SHELLSTATUS),)
$(error $(ROOT).env needs GNU make >= 4.2 to be validated (no .SHELLSTATUS); found make $(MAKE_VERSION). Upgrade make, or remove .env)
endif
ifneq ($(.SHELLSTATUS),0)
$(error $(ROOT).env rejected (reason above); fix that line or remove .env)
endif
endif
# Records are KEY<US>VALUE<RS>; spaces inside a value travel as <GS> so make's word
# functions keep each record whole. A .env value is used only when the variable has
# no command-line or environment value (`$(origin)` undefined/default).
_env_recs := $(subst $(_RS), ,$(subst $(space),$(_SP),$(_env_raw)))
_env_get = $(subst $(_SP),$(space),$(patsubst $(1)$(_US)%,%,$(filter $(1)$(_US)%,$(_env_recs))))
$(foreach k,$(ENV_FILE_KEYS),$(if $(filter undefined default,$(origin $(k))),$(if $(filter $(k)$(_US)%,$(_env_recs)),$(eval $(k) := $$(call _env_get,$(k))))))
# WORKSPACE is honoured only when its value came from an assignment on THIS make's
# own argv: CI tools (Jenkins) export a WORKSPACE of their own, and make also gives
# `command line` origin to a WORKSPACE set in MAKEFLAGS (the environment's, or a
# parent make's), in any assignment form (=, :=, ::=, :::=, +=, ?=, !=). So make's
# own argv is read, NUL-safe, from /proc/<make pid>/cmdline (the $(shell)'s parent):
# argv[0] and every option argument are skipped (the word after a short option
# cluster ending in C f I o W E, or after any prefix, ambiguous ones included, of
# one of the long options listed below, given without `=`; nothing after `--` is an option), the LAST
# `WORKSPACE=`, `:=`, `::=` or `:::=` word (whole word, by string operations: a bash
# regex did not match a value holding a newline (measured)) is taken (not +=, ?=, !=: their effective
# value is not the word's), and it is honoured only when its value, leading blanks
# stripped as make strips them, is byte-equal to make's effective value. Both sides
# are compared with `\` doubled and a newline written `\n` (a bijection), because
# make drops a raw newline from a $(shell) command line. The shell
# prints only ok / makeflags / unverifiable, never an argument. `$(MAKE) ...
# WORKSPACE=...` from a parent make counts: it is argv. No /proc (not Linux) means
# not honoured, with a warning. Read here, before the line below turns an environment
# value into a `file` one. _WS_ORIGIN: `command line` (honoured), `makeflags` /
# `unverifiable` (ignored), or make's own origin (ignored when set). Parentheses in
# the shell are balanced (`(pat)` case arms) because make counts them.
ifneq ($(filter WORKSPACE,$(_CMDLINE_VARS)),)
define _WS_NL


endef
_WS_WANT := $(subst ','\'',$(subst $(_WS_NL),\n,$(subst \,\\,$(value WORKSPACE))))
_WS_ARGV := $(shell f=/proc/$$PPID/cmdline; want='$(_WS_WANT)'; \
  if [ ! -r "$$f" ]; then echo unverifiable; exit 0; fi; \
  skip=1; end=0; found=0; last=; \
  while IFS= read -r -d '' a; do \
    if [ "$$skip" = 1 ]; then skip=0; continue; fi; \
    if [ "$$end" = 0 ]; then \
      case $$a in \
        (--) end=1; continue;; \
        (--*=*) continue;; \
        (--?*) n=$${a#--}; for o in directory file makefile include-dir old-file assume-old what-if new-file assume-new eval jobserver-auth jobserver-fds jobserver-style temp-stdin; do case $$o in ("$$n"*) skip=1;; esac; done; continue;; \
        (-?*) c=$${a#-}; while [ -n "$$c" ]; do h=$${c%"$${c#?}"}; c=$${c#?}; case $$h in ([CfIoWE]) if [ -z "$$c" ]; then skip=1; fi; break;; ([jlO]) break;; esac; done; continue;; \
      esac; \
    fi; \
    case $$a in (WORKSPACE*=*) ;; (*) continue;; esac; \
    n=$${a%%=*}; n=$${n#WORKSPACE}; n=$${n%:}; n=$${n%:}; n=$${n%:}; \
    case $$n in (*[![:space:]]*) continue;; esac; \
    v=$${a#*=}; last=$${v#"$${v%%[![:space:]]*}"}; found=1; \
    last=$${last//\\/\\\\}; last=$${last//$$'\n'/\\n}; \
  done < "$$f"; \
  if [ "$$found" = 1 ] && [ "$$last" = "$$want" ]; then echo ok; else echo makeflags; fi)
_WS_ORIGIN := $(if $(filter ok,$(_WS_ARGV)),command line,$(or $(_WS_ARGV),unverifiable))
else
_WS_ORIGIN := $(origin WORKSPACE)
endif
# An environment value is a RECURSIVE make variable (a `$` in it would be expanded):
# turn it into a simple one holding the exact bytes.
# Also the variables recipes and parse-time checks read that are not in RUNTIME_VARS
# (IMG is in _NL_VARS, expanded at parse time; SSH_AUTH_SOCK and HOME are expanded
# at parse time by RUN_CREDS' $(wildcard) under TRUST_CONTAINER=1).
$(foreach k,$(RUNTIME_VARS) IMG MANIFESTS MODE ALLOW_LOCAL_PUSH SSH_AUTH_SOCK HOME,$(if $(filter environment%,$(origin $(k))),$(eval $(k) := $$(value $(k)))))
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
DOCKER_SOCKET       ?=
DOCKER_SOCKET_PATH  ?=
DOCKER_NESTED       ?=
PODMAN_SOCKET       ?=
PODMAN_SOCKET_PATH  ?=
PODMAN_NESTED       ?=
DOCKERD_WAIT_SECONDS ?=
WORKSPACE           ?=
SIGN_COMMITS        ?=
GOPRIVATE           ?= $(if $(GITHUB_USER),github.com/$(GITHUB_USER))
# Identity reaches `docker run` BY NAME (-e VAR), never pasted into the command line,
# so a quote, `$` or backtick in a value can neither break nor run anything. Resolve
# each ONCE into a simple variable first: an exported recursive `$(shell …)` variable
# is re-expanded for every later $(shell) call, which recurses forever.
RUN_EXPORTS := GIT_USER_NAME GIT_USER_EMAIL GITHUB_USER GPG_SIGNING_KEY GOPRIVATE
$(foreach v,$(RUN_EXPORTS),$(if $(filter command% override,$(origin $(v))),,$(eval $(v) := $$($(v)))))
export $(RUN_EXPORTS)

# _shq: one value single-quoted for a shell (full comment at its users, below).
_shq = '$(subst ','\'',$(1))'

# Registry — GitHub Container Registry. Auth uses a GitHub PAT (GITHUB_PAT) with
# write:packages. `:=` (not `?=`) so an exported value in the shell can't silently
# redirect builds/publishes; override on the command line (`make REGISTRY_OWNER=x`).
# REGISTRY_OWNER is the image namespace, DERIVED from the git `origin` remote
# (lowercased, as GHCR requires), so a fork builds and publishes under its own
# namespace. Lenient here; `check-registry` validates it only for the targets that
# need it (build/push/login/run), so `make help`/`lint` work in any checkout.
# The URL is never echoed (it can carry an embedded token).
# The origin is read from THIS Makefile's checkout (ROOT), never make's cwd: run as
# `make -C ~/projects/docker-ubuntu` or `make -f .../Makefile` from a project, the
# cwd is another repo with another owner.
IMAGE_REGISTRY := ghcr.io
REGISTRY_OWNER := $(shell git -C $(call _shq,$(ROOT)) remote get-url origin 2>/dev/null \
  | sed -nE 's#^(.*@|https?://([^/@]*@)?|ssh://([^/@]*@)?)?github\.com[:/]([^/]+)/[^/]+$$#\4#p' \
  | tr '[:upper:]' '[:lower:]')
# Login for `make login` (the PAT's account); defaults to GITHUB_USER, then the owner.
REGISTRY_USER ?= $(or $(GITHUB_USER),$(REGISTRY_OWNER))

IMAGE      := docker-ubuntu-base
IMAGE_JAVA := docker-ubuntu-java
IMAGE_GO   := docker-ubuntu-go
IMAGE_DOTNET := docker-ubuntu-dotnet
# The images CI publishes (main.yml/build-images.yml).
# build-push-all is derived from it, and a failed run-* pull offers the upstream
# namespace only for these. UPSTREAM_OWNER: the namespace this repo publishes to
# (documented convention, the GitHub owner of AndriyKalashnykov/docker-ubuntu).
PUBLISHED_IMAGES := base java dotnet go
UPSTREAM_OWNER   := andriykalashnykov

IMAGE_NAME                   := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE):$(UBUNTU_VERSION)
IMAGE_INLINE_CACHE_NAME      := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE)-cache:$(UBUNTU_VERSION)
IMAGE_JAVA_NAME              := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_JAVA):$(UBUNTU_VERSION)
IMAGE_JAVA_INLINE_CACHE_NAME := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_JAVA)-cache:$(UBUNTU_VERSION)
IMAGE_GO_NAME                := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_GO):$(UBUNTU_VERSION)
IMAGE_GO_INLINE_CACHE_NAME   := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_GO)-cache:$(UBUNTU_VERSION)
IMAGE_DOTNET_NAME              := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_DOTNET):$(UBUNTU_VERSION)
IMAGE_DOTNET_INLINE_CACHE_NAME := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE_DOTNET)-cache:$(UBUNTU_VERSION)
# What the variant Dockerfiles build FROM (they carry no owner default).
BASE_IMAGE := $(IMAGE_REGISTRY)/$(REGISTRY_OWNER)/$(IMAGE)

export DOCKER_BUILDKIT=1

# Runtime credentials for EVERY run-* target (base/java/dotnet/go alike), set up in
# the container by base/scripts/setup-credentials.sh on the private /run/docker-ubuntu
# tmpfs that run-image mounts (never /dev/shm). Nothing is baked into an image.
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
# _shq single-quotes ONE value for the recipe shell: the shell sees exactly one word
# with nothing expanded (`$`, backtick, `'`, space are literal). It does nothing for
# make itself: $(wildcard) splits a path on whitespace and expands * ? [, so a host
# path with whitespace or a glob character would be silently skipped or reach docker
# unexpanded. check-host-paths (a prerequisite of every run-*) refuses those first.
# (_shq itself is defined above REGISTRY_OWNER, its first parse-time user.)
# _shq_mk: the same, for a value handed to a sub-make as VAR=value on its command
# line. That make keeps a command-line value raw (_CMDLINE_VARS, top of this file),
# so nothing is doubled.
_shq_mk = $(call _shq,$(1))
# Recipe-time image lookups for delete-*/cleanup. Nothing asks docker at PARSE time:
# a parse-time $(shell docker ...) ran ~22 docker calls on every make invocation
# (`make help` included) and pasted IMAGE_NAME/REGISTRY_OWNER into a shell unquoted.
# _rmi_ref REF: remove every local image REF matches (the command is echoed).
_rmi_ref = ids="$$(docker images --filter=reference=$(call _shq,$(1)) --format '{{.ID}}')"; [ -z "$$ids" ] || { echo docker rmi -f $$ids; docker rmi -f $$ids; }
# _rmi_label KEY: remove the images carrying label KEY. No image sets a label with
# this KEY today, so it removes nothing (kept as-is; see the backlog in CLAUDE.md).
_rmi_label = ids="$$(docker images -q --filter label=$(call _shq,$(1)))"; [ -z "$$ids" ] || docker rmi -f $$ids
HOST_GPG_AGENT_SOCK := $(shell gpgconf --list-dirs agent-extra-socket 2>/dev/null)
tab := $(shell printf '\t')
define _nl


endef
# A newline in a registry/image selector would split a recipe's shell command (and
# _shq cannot quote across it): refused at parse time, naming the variable only.
_NL_VARS := REGISTRY_OWNER IMAGE_REGISTRY UBUNTU_VERSION IMAGE_NAME IMAGE_INLINE_CACHE_NAME \
            IMAGE_JAVA_NAME IMAGE_JAVA_INLINE_CACHE_NAME IMAGE_GO_NAME IMAGE_GO_INLINE_CACHE_NAME \
            IMAGE_DOTNET_NAME IMAGE_DOTNET_INLINE_CACHE_NAME BASE_IMAGE IMG
_NL_BAD := $(strip $(foreach v,$(_NL_VARS),$(if $(findstring $(_nl),$($(v))),$(v))))
ifneq ($(_NL_BAD),)
$(error $(_NL_BAD): contains a newline; a registry or image name must be a single line)
endif
_bad_path = $(or $(findstring $(space),$(1)),$(findstring $(tab),$(1)),$(findstring $(_nl),$(1)),$(findstring *,$(1)),$(findstring ?,$(1)),$(findstring [,$(1)))
# Container opt-ins for every run-* (README "Containers inside a dev container (Docker and podman)").
# Each is ON only for exactly 1; empty or 0 is off; anything else is refused by the
# run-* RECIPE (never a parse-time $(error): help/lint must keep working with any
# value exported). Decided here at make time, so a value is never pasted into a shell.
OPTIN_VARS := DOCKER_SOCKET DOCKER_NESTED PODMAN_SOCKET PODMAN_NESTED
# _opt_bad VAR: non-empty unless VAR is empty, 0 or 1 (one word: "1 1" is refused).
_opt_bad = $(strip $(filter-out 0 1,$($(1))) $(filter-out 0 1,$(words $($(1)))))
# _opt_on VAR: 1 when VAR is exactly 1, else empty.
_opt_on = $(if $(call _opt_bad,$(1)),,$(filter 1,$($(1))))
_OPT_BAD = $(strip $(foreach v,$(OPTIN_VARS),$(if $(call _opt_bad,$(v)),$(v))))
# The active opt-ins as "VAR=1, VAR=1" (for the "NOT forwarded" notice).
_OPT_ON_LIST = $(subst $(space),$(comma)$(space),$(strip $(foreach v,$(OPTIN_VARS),$(if $(call _opt_on,$(v)),$(v)=1))))
# WORKSPACE: the project directory run-* mounts (README "Quick start"). Active only
# when set on the make command line (an environment value is ignored with a warning).
_WS = $(if $(filter command line,$(_WS_ORIGIN)),$(WORKSPACE))
# Every host path that goes through $(wildcard) below (the agent sockets and ~/.ssh
# only matter with TRUST_CONTAINER=1), plus the socket paths an opt-in pastes into
# the run-* recipe (only while that opt-in is on) and an active WORKSPACE: a newline
# there would split it.
_HOST_PATH_VARS := GPG_SECRET_KEY_FILE GPG_OWNERTRUST_FILE $(if $(filter 1,$(TRUST_CONTAINER)),SSH_AUTH_SOCK HOST_GPG_AGENT_SOCK HOME) \
                   $(if $(call _opt_on,DOCKER_SOCKET),DOCKER_SOCKET_PATH) $(if $(call _opt_on,PODMAN_SOCKET),PODMAN_SOCKET_PATH) \
                   $(if $(_WS),WORKSPACE)
_BAD_HOST_PATHS := $(strip $(foreach v,$(_HOST_PATH_VARS),$(if $(call _bad_path,$($(v))),$(v))))
RUN_CREDS :=
ifeq ($(TRUST_CONTAINER),1)
ifneq ($(and $(SSH_AUTH_SOCK),$(wildcard $(SSH_AUTH_SOCK))),)
RUN_CREDS += -v $(call _shq,$(SSH_AUTH_SOCK)):/run/host-ssh-agent.sock -e SSH_AUTH_SOCK=/run/host-ssh-agent.sock
endif
RUN_CREDS += $(foreach k,$(wildcard $(addprefix $(HOME)/.ssh/,id_ed25519 id_ed25519.pub id_ecdsa id_ecdsa.pub id_rsa id_rsa.pub)),-v $(call _shq,$(k)):/run/host-ssh/$(notdir $(k)):ro)
ifneq ($(and $(GPG_SIGNING_KEY),$(HOST_GPG_AGENT_SOCK),$(wildcard $(HOST_GPG_AGENT_SOCK))),)
RUN_CREDS += -v $(call _shq,$(HOST_GPG_AGENT_SOCK)):/run/host-gpg-agent.sock
endif
endif
# An explicitly configured key file is its own opt-in (used when no agent is forwarded).
ifneq ($(and $(GPG_SECRET_KEY_FILE),$(wildcard $(GPG_SECRET_KEY_FILE))),)
RUN_CREDS += -v $(call _shq,$(GPG_SECRET_KEY_FILE)):/run/host-gpg/secret.key:ro
endif
ifneq ($(and $(GPG_OWNERTRUST_FILE),$(wildcard $(GPG_OWNERTRUST_FILE))),)
RUN_CREDS += -v $(call _shq,$(GPG_OWNERTRUST_FILE)):/run/host-gpg/ownertrust.txt:ro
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
# In the container, setup-credentials.sh writes keys and config only to the
# private tmpfs /run/docker-ubuntu, owned by the image user: its uid/gid come from
# the IMAGE being run (DEV_UID/DEV_GID), never from USER_UID/USER_GID, which only
# say what the NEXT build would use. TRUST_CONTAINER is decided here, at make time
# ($(filter 1,...)), never pasted raw into the shell. $(comma) keeps the Docker-
# socket warning one $(if) argument.
# Absence is decided POSITIVELY: `docker image ls -q -- REF` exits 0 and prints
# nothing (a failed ls, e.g. the daemon down, is refused without a pull; an inspect
# failure is never read as "absent": podman-docker fails `{{println .Id}}` with rc
# 125 on a present image, hence `.ID`, which docker and podman both answer). Only then
# is REF pulled. The image is then resolved ONCE, by one `docker image inspect` that
# returns its id and its DEV_UID/DEV_GID/DEV_USER, and `docker run` starts that id
# (sha256:<hex> from docker, bare <hex> from podman-docker): a tag re-pointed
# between the inspect and the run (a concurrent build or pull) cannot hand the
# container a uid/user read from a different image. $(2) (extra docker args) may use
# the shell variables rt_user/rt_uid/rt_gid set here.
# Container opt-ins (OPTIN_VARS; on/off decided at make time, flags collected in o):
#   DOCKER_SOCKET  the host Docker socket at /var/run/docker.sock: its path from the
#                  current `docker context` (unix:// only) unless DOCKER_SOCKET_PATH.
#   PODMAN_SOCKET  the host's rootless podman socket at /run/podman/podman.sock with
#                  CONTAINER_HOST (podman then runs --remote); default path
#                  $XDG_RUNTIME_DIR/podman/podman.sock unless PODMAN_SOCKET_PATH.
#   Both: the path must be absolute, without `:` or `,` (docker -v syntax), and a
#   socket (stat follows a symlink); its gid is read into a variable BEFORE docker run
#   (a failed substitution inside the docker run arguments does not trip set -e), and a
#   rootless or userns-remapped outer engine is refused (the socket would be owned by
#   an unmapped root inside).
#   DOCKER_NESTED  dockerd inside: --privileged --init, /var/lib/docker on an anonymous
#                  volume (--rm removes it); entry.sh starts dockerd (start-dockerd.sh).
#   PODMAN_NESTED  podman inside: the four measured minimum relaxations (CAP_SYS_ADMIN,
#                  apparmor/seccomp/systempaths unconfined; dropping any one fails),
#                  /dev/net/tun for slirp4netns, container storage on an anonymous
#                  volume at ~/.local/share/containers (base pre-creates it owned by the
#                  user, so the volume inherits that). Under DOCKER_NESTED, --privileged
#                  already covers the relaxations; only the volume is added.
#   DOCKER_SOCKET with DOCKER_NESTED is refused: both own /var/run/docker.sock.
#   PODMAN_SOCKET with PODMAN_NESTED is refused: CONTAINER_HOST makes every podman
#   call --remote, so the "nested" podman would silently run on the host.
#   The nested opt-ins need the image's own support (entry.sh starting dockerd,
#   containers.conf, the storage dir): an image whose Env lacks DEV_NESTED_OPTINS=1
#   (built before them) is refused, read from the same single inspect.
#   DOCKERD_WAIT_SECONDS (DOCKER_NESTED only): validated here as 0-9999 and passed by
#   value (-e NAME=digits); start-dockerd.sh validates it again.
#   `docker info` must SUCCEED for the socket opt-ins (daemon down: docker 29 prints
#   `[]` and exits 1; podman-docker exits 125): its status is tested, not its output.
# Each active opt-in prints one warning line on stderr saying what it grants, and the
# "NOT forwarded" notice names every active opt-in, since each can read the host's
# agents, keys and token without TRUST_CONTAINER.
# WORKSPACE=/abs/dir (command line only; _WS): the project, bind-mounted at the SAME
# absolute path (so a host-path bind mount made from inside through DOCKER_SOCKET, e.g.
# by Testcontainers, resolves on the host) and used as the working directory. Refused
# before the inspect: a relative path (zsh does not expand ~ after =), `,` or `"`
# (--mount CSV), a path that does not resolve (realpath -e) to a directory, one not
# strictly below the host's resolved $HOME, and a hidden first component under it
# (~/.ssh, ~/.gnupg, ~/.config, ~/.docker: derived, not a list). Refused after it:
# the image user's home /home/<DEV_USER> (equal, parent or child). Warnings, never
# refusals: what it grants (code in .git/hooks runs as you on the host), a directory
# owner other than the image uid, a rootless/userns engine (looks root-owned inside).
comma := ,
# Ends every opt-in refusal of run-image: where the fix for each one is written down.
# Format "; see FILE: HEADING"; check-env-test.sh asserts FILE has that heading.
OPTIN_SEE := ; see docs/containers.md: Troubleshooting
# In a run-* recipe: the image's short name (run-java -> java), for "make build-java",
# and the active nested opt-ins, for the missing-marker refusal.
_RUN_IMG = $(patsubst run-%,%,$@)
_NESTED_ON = $(strip $(if $(call _opt_on,DOCKER_NESTED),DOCKER_NESTED=1) $(if $(call _opt_on,PODMAN_NESTED),PODMAN_NESTED=1))
define run-image
	@set -euo pipefail; \
	$(if $(_OPT_BAD),echo "ERROR: $(_OPT_BAD): must be exactly 1 (on) or empty/0 (off)$(OPTIN_SEE)" >&2; exit 1;) \
	$(if $(and $(call _opt_on,DOCKER_SOCKET),$(call _opt_on,DOCKER_NESTED)),echo "ERROR: DOCKER_SOCKET=1 and DOCKER_NESTED=1 both own /var/run/docker.sock in the container; use one$(OPTIN_SEE)" >&2; exit 1;) \
	$(if $(and $(call _opt_on,PODMAN_SOCKET),$(call _opt_on,PODMAN_NESTED)),echo "ERROR: PODMAN_SOCKET=1 and PODMAN_NESTED=1: CONTAINER_HOST would send every podman call to the host$(comma) so nothing would run nested; use one$(OPTIN_SEE)" >&2; exit 1;) \
	$(if $(and $(call _opt_on,DOCKER_NESTED),$(findstring $(_nl),$(DOCKERD_WAIT_SECONDS))),echo "ERROR: DOCKERD_WAIT_SECONDS: contains a newline; must be a whole number of seconds$(OPTIN_SEE)" >&2; exit 1;) \
	dws=$(if $(and $(call _opt_on,DOCKER_NESTED),$(if $(findstring $(_nl),$(DOCKERD_WAIT_SECONDS)),,1)),$(call _shq,$(DOCKERD_WAIT_SECONDS)),''); \
	if [ -n "$$dws" ] && ! [[ "$$dws" =~ ^(0|[1-9][0-9]{0,3})$$ ]]; then \
		printf 'ERROR: DOCKERD_WAIT_SECONDS %q: must be a whole number of seconds, 0-9999, without a leading zero$(OPTIN_SEE)\n' "$$dws" >&2; exit 1; fi; \
	want_ds=$(if $(call _opt_on,DOCKER_SOCKET),1,0); want_ps=$(if $(call _opt_on,PODMAN_SOCKET),1,0); \
	want_dn=$(if $(call _opt_on,DOCKER_NESTED),1,0); want_pn=$(if $(call _opt_on,PODMAN_NESTED),1,0); \
	sock_gid() { local v="$$1" p="$$2" hint="$$3" g; \
		if [[ "$$p" != /* || "$$p" == *[:,]* ]]; then printf 'ERROR: %s %q: must be an absolute path without : or ,$(OPTIN_SEE)\n' "$$v" "$$p" >&2; return 1; fi; \
		if [ ! -S "$$p" ]; then printf 'ERROR: %s %q: no socket there%s$(OPTIN_SEE)\n' "$$v" "$$p" "$$hint" >&2; return 1; fi; \
		g="$$(stat -Lc %g -- "$$p" 2>/dev/null || true)"; \
		if ! [[ "$$g" =~ ^[0-9]+$$ ]]; then printf 'ERROR: %s %q: cannot read its group$(OPTIN_SEE)\n' "$$v" "$$p" >&2; return 1; fi; \
		printf '%s' "$$g"; }; \
	trust=$(if $(filter 1,$(TRUST_CONTAINER)),1,0); o=(); secopts=''; \
	if [ "$$want_ds" = 1 ] || [ "$$want_ps" = 1 ]; then \
		if ! secopts="$$(docker info --format '{{.SecurityOptions}}' 2>/dev/null)" || [ -z "$$secopts" ]; then \
			echo "ERROR: DOCKER_SOCKET/PODMAN_SOCKET: docker info failed: the Docker daemon is not running, or docker is podman-docker; these opt-ins support a Docker engine only$(OPTIN_SEE)" >&2; exit 1; fi; \
		case "$$secopts" in *name=rootless*|*name=userns*) echo "ERROR: DOCKER_SOCKET/PODMAN_SOCKET with a rootless or userns-remapped Docker engine is not supported yet: the socket is root-owned inside the container$(OPTIN_SEE)" >&2; exit 1 ;; esac; \
	fi; \
	if [ "$$want_ds" = 1 ]; then \
		dsp=$(if $(call _opt_on,DOCKER_SOCKET),$(call _shq,$(DOCKER_SOCKET_PATH)),''); \
		if [ -z "$$dsp" ]; then \
			ep="$$(docker context inspect -f '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"; \
			case "$$ep" in \
				unix:///*) dsp="$${ep#unix://}" ;; \
				'') echo "ERROR: DOCKER_SOCKET=1: cannot read the current docker context endpoint (run-* needs a local daemon: docker context use default)$(OPTIN_SEE)" >&2; exit 1 ;; \
				*) printf 'ERROR: DOCKER_SOCKET=1: docker context endpoint %q is not a local unix socket; only a local socket can be mounted (run-* needs a local daemon: docker context use default)$(OPTIN_SEE)\n' "$$ep" >&2; exit 1 ;; \
			esac; \
		fi; \
		dgid="$$(sock_gid DOCKER_SOCKET_PATH "$$dsp" ' (check DOCKER_SOCKET_PATH, or the current context: docker context ls)')"; \
		o+=(--group-add "$$dgid" -v "$$dsp:/var/run/docker.sock"); \
	fi; \
	if [ "$$want_ps" = 1 ]; then \
		psp=$(if $(call _opt_on,PODMAN_SOCKET),$(call _shq,$(PODMAN_SOCKET_PATH)),''); \
		if [ -z "$$psp" ]; then \
			if [ -z "$${XDG_RUNTIME_DIR:-}" ]; then echo "ERROR: PODMAN_SOCKET=1: XDG_RUNTIME_DIR is empty, so the default socket path cannot be derived; run from a login session where systemctl --user enable --now podman.socket works, or set PODMAN_SOCKET_PATH$(OPTIN_SEE)" >&2; exit 1; fi; \
			psp="$$XDG_RUNTIME_DIR/podman/podman.sock"; \
		fi; \
		pgid="$$(sock_gid PODMAN_SOCKET_PATH "$$psp" ' (start it: systemctl --user enable --now podman.socket)')"; \
		o+=(--group-add "$$pgid" -v "$$psp:/run/podman/podman.sock" -e CONTAINER_HOST=unix:///run/podman/podman.sock); \
	fi; \
	ws=$(if $(and $(_WS),$(if $(findstring $(_nl),$(_WS)),,1)),$(call _shq,$(_WS)),''); wsr=''; \
	if [ -n "$$ws" ]; then \
		if [[ "$$ws" != /* ]]; then echo 'ERROR: WORKSPACE: must be an absolute path: use WORKSPACE="$$PWD" or WORKSPACE=$$HOME/<dir> (zsh does not expand ~ after =)' >&2; exit 1; fi; \
		if [[ "$$ws" == *[,\"]* ]]; then echo 'ERROR: WORKSPACE: may not contain , or " (docker --mount syntax); rename the directory' >&2; exit 1; fi; \
		wsr="$$(realpath -e -- "$$ws" 2>/dev/null || true)"; \
		if [ -z "$$wsr" ] || [ ! -d "$$wsr" ]; then echo 'ERROR: WORKSPACE: not an existing directory' >&2; exit 1; fi; \
		if [[ "$$wsr" == *[,\"]* || "$$wsr" == *[[:space:]]* || "$$wsr" == *[*?[]* ]]; then echo 'ERROR: WORKSPACE: resolves (through a symlink) to a path with whitespace, a glob character, , or "; rename the directory' >&2; exit 1; fi; \
		hr="$$(realpath -e -- "$${HOME:-}" 2>/dev/null || true)"; \
		if [ -z "$$hr" ] || [ "$$hr" = / ]; then echo 'ERROR: WORKSPACE: cannot resolve your HOME directory' >&2; exit 1; fi; \
		if [ "$$wsr" = "$$hr" ]; then echo 'ERROR: WORKSPACE: is your home directory itself; give a project directory below it' >&2; exit 1; fi; \
		case "$$hr/" in "$${wsr%/}/"*) echo 'ERROR: WORKSPACE: is a parent of your home directory; give a project directory below your home' >&2; exit 1 ;; esac; \
		case "$$wsr" in "$$hr"/?*) ;; *) echo 'ERROR: WORKSPACE: is outside your home directory; only projects below your home are supported' >&2; exit 1 ;; esac; \
		case "$${wsr#"$$hr"/}" in .*) echo 'ERROR: WORKSPACE: is in a hidden directory of your home (~/.ssh, ~/.gnupg, ~/.config, ...); give a project directory' >&2; exit 1 ;; esac; \
		if [ -z "$$secopts" ]; then secopts="$$(docker info --format '{{.SecurityOptions}}' 2>/dev/null || true)"; fi; \
	fi; \
	ref=$(call _shq,$(1)); pulled=0; \
	fmt='{{println .ID}}{{range .Config.Env}}{{println .}}{{end}}{{range .RepoDigests}}{{printf "@digest %s\n" .}}{{end}}'; \
	if ! ids="$$(docker image ls -q -- "$$ref")"; then \
		echo "ERROR: docker image ls failed (docker's error is above): is the Docker daemon running?" >&2; exit 1; fi; \
	if [ -z "$$ids" ]; then \
		printf 'run: %s is not local; pulling it\n' "$$ref" >&2; \
		if ! docker pull -- "$$ref" >&2; then \
			echo "ERROR: docker pull $$ref failed (docker's error is above); build it locally: make build-$(_RUN_IMG)" >&2; \
			echo "  hint: the images are linux/amd64 only" >&2; \
			echo "  hint: a stale GHCR login can refuse public pulls: docker logout "$(call _shq,$(IMAGE_REGISTRY)) >&2; \
			$(if $(and $(filter $(_RUN_IMG),$(PUBLISHED_IMAGES)),$(filter-out $(UPSTREAM_OWNER),$(REGISTRY_OWNER))),echo "  hint: or use the upstream images: make $@ REGISTRY_OWNER=$(UPSTREAM_OWNER)" >&2;) \
			exit 1; fi; \
		pulled=1; \
	fi; \
	meta="$$(docker image inspect -f "$$fmt" "$$ref" 2>/dev/null || true)"; \
	rt_id="$$(sed -n 1p <<< "$$meta")"; \
	rt_uid="$$(sed -n '2,$$ {/^DEV_UID=/{s///p;q;}}' <<< "$$meta")"; rt_gid="$$(sed -n '2,$$ {/^DEV_GID=/{s///p;q;}}' <<< "$$meta")"; \
	rt_user="$$(sed -n '2,$$ {/^DEV_USER=/{s///p;q;}}' <<< "$$meta")"; \
	if ! [[ "$$rt_id" =~ ^(sha256:)?[0-9a-f]{64}$$ ]]; then \
		echo "ERROR: cannot resolve image $$ref to an image id; build it: make build-$(_RUN_IMG)" >&2; exit 1; fi; \
	if [ "$$pulled" = 1 ]; then \
		dg="$$(awk -v r="$${ref%:*}@" 'index($$0, "@digest " r) == 1 { print substr($$0, 9); exit }' <<< "$$meta")"; \
		printf 'run: pulled %s\n' "$${dg:-$$rt_id (no registry digest reported)}" >&2; fi; \
	if ! [[ "$$rt_uid" =~ ^[0-9]+$$ && "$$rt_gid" =~ ^[0-9]+$$ && "$$rt_user" =~ ^[a-z_][a-z0-9_-]*$$ ]]; then \
		if [ "$$pulled" = 1 ]; then echo "ERROR: cannot read DEV_UID/DEV_GID/DEV_USER from the published image $$ref; build it locally: make build-$(_RUN_IMG)" >&2; \
		else echo "ERROR: cannot read DEV_UID/DEV_GID/DEV_USER from image $$ref (built from an older base?): rebuild it (make build-$(_RUN_IMG)) or update it: docker pull -- $$ref" >&2; fi; \
		exit 1; fi; \
	if [ "$$want_dn" = 1 ] || [ "$$want_pn" = 1 ]; then \
		rt_nested="$$(sed -n '2,$$ {/^DEV_NESTED_OPTINS=/{s///p;q;}}' <<< "$$meta")"; \
		if [ "$$rt_nested" != 1 ]; then \
			if [ "$$pulled" = 1 ]; then echo "ERROR: $(_NESTED_ON): the published image $$ref has no DEV_NESTED_OPTINS=1; build it locally: make build-$(_RUN_IMG)$(OPTIN_SEE)" >&2; \
			else echo "ERROR: $(_NESTED_ON): image $$ref has no DEV_NESTED_OPTINS=1 (built before the nested opt-ins); rebuild it (make build-$(_RUN_IMG)) or update it: docker pull -- $$ref$(OPTIN_SEE)" >&2; fi; \
			exit 1; fi; \
	fi; \
	if [ "$$want_dn" = 1 ]; then o+=(--privileged --init -v /var/lib/docker -e DOCKER_NESTED=1); \
		if [ -n "$$dws" ]; then o+=(-e "DOCKERD_WAIT_SECONDS=$$dws"); fi; fi; \
	if [ "$$want_pn" = 1 ]; then \
		if [ "$$want_dn" != 1 ]; then o+=(--cap-add SYS_ADMIN --security-opt apparmor=unconfined --security-opt seccomp=unconfined --security-opt systempaths=unconfined --device /dev/net/tun); fi; \
		o+=(-v "/home/$$rt_user/.local/share/containers"); \
	fi; \
	if [ -n "$$wsr" ]; then \
		case "$$wsr/" in "/home/$$rt_user/"*) wsimg=1 ;; *) case "/home/$$rt_user/" in "$$wsr/"*) wsimg=1 ;; *) wsimg=0 ;; esac ;; esac; \
		if [ "$$wsimg" = 1 ]; then printf 'ERROR: WORKSPACE: overlaps /home/%s, the home of the image user: the mount would hide or expose its toolchain; build the image for another user name: make build-$(_RUN_IMG) USER_NAME=<name>\n' "$$rt_user" >&2; exit 1; fi; \
		o+=(--mount "type=bind,src=$$wsr,dst=$$wsr" -w "$$wsr"); \
	fi; \
	sec="$$(mktemp -d -p "$${XDG_RUNTIME_DIR:-/dev/shm}" docker-ubuntu.XXXXXX)"; \
	trap 'rm -rf "$$sec"' EXIT; chmod 700 "$$sec"; m=(); \
	if [ -n "$${GITHUB_PAT:-}" ]; then printf '%s' "$$GITHUB_PAT" > "$$sec/github_pat"; \
	elif [ "$$trust" = 1 ] && command -v gh >/dev/null 2>&1; then gh auth token > "$$sec/github_pat" 2>/dev/null || rm -f "$$sec/github_pat"; fi; \
	if [ -s "$$sec/github_pat" ]; then chmod 644 "$$sec/github_pat"; m+=(-v "$$sec/github_pat:/run/secrets/github_pat:ro"); fi; \
	if [ -n "$${GPG_PASSPHRASE:-}" ]; then printf '%s' "$$GPG_PASSPHRASE" > "$$sec/gpg_passphrase"; chmod 644 "$$sec/gpg_passphrase"; m+=(-v "$$sec/gpg_passphrase:/run/secrets/gpg_passphrase:ro"); fi; \
	if [ -n "$${USER_PWD:-}" ]; then printf '%s' "$$USER_PWD" > "$$sec/user_password"; chmod 644 "$$sec/user_password"; m+=(-v "$$sec/user_password:/run/secrets/user_password:ro"); fi; \
	if [ -n "$${ROOT_PWD:-}" ]; then printf '%s' "$$ROOT_PWD" > "$$sec/root_password"; chmod 644 "$$sec/root_password"; m+=(-v "$$sec/root_password:/run/secrets/root_password:ro"); fi; \
	if [ "$$trust" = 1 ] && [ -n "$${GPG_SIGNING_KEY:-}" ] && [ -S $(call _shq,$(HOST_GPG_AGENT_SOCK)) ]; then \
		if gpg --export --armor -- "$$GPG_SIGNING_KEY" > "$$sec/public.key" 2>/dev/null && [ -s "$$sec/public.key" ]; then \
			chmod 644 "$$sec/public.key"; m+=(-v "$$sec/public.key:/run/host-gpg/public.key:ro" -e GPG_SIGNING_KEY); \
		else echo "run: GPG_SIGNING_KEY not found in the host keyring; signing stays off" >&2; fi; \
	fi; \
	if [ "$$trust" != 1 ]; then echo "run: host ssh/gpg agents, ~/.ssh keys and the gh token are NOT forwarded (TRUST_CONTAINER=1 forwards them; see README)$(if $(_OPT_ON_LIST),$(comma) but $(_OPT_ON_LIST) can read them from the host)" >&2; fi; \
	$(if $(call _opt_on,DOCKER_SOCKET),echo "run: DOCKER_SOCKET=1: the host Docker socket is mounted: any process in this container is root on the host" >&2;) \
	$(if $(call _opt_on,PODMAN_SOCKET),echo "run: PODMAN_SOCKET=1: the host podman socket is forwarded: it acts as your host account (it can mount your home)$(comma) and so as root on the host the next time you use sudo or docker" >&2;) \
	$(if $(call _opt_on,DOCKER_NESTED),echo "run: DOCKER_NESTED=1: --privileged (every host device and capability$(comma) no seccomp/AppArmor) plus passwordless sudo: any process in this container is root on the host" >&2;) \
	$(if $(call _opt_on,PODMAN_NESTED),echo "run: PODMAN_NESTED=1: CAP_SYS_ADMIN with no seccomp$(comma) AppArmor or /proc masking lets sudo write host-global /proc/sys (kernel.core_pattern): any process in this container is root on the host" >&2;) \
	$(if $(and $(SIGN_COMMITS),$(filter-out 1,$(SIGN_COMMITS))),echo "run: SIGN_COMMITS is set but not 1; ignored (only exactly 1 enables it)" >&2;) \
	$(if $(and $(DOCKERD_WAIT_SECONDS),$(if $(call _opt_on,DOCKER_NESTED),,1)),echo "run: DOCKERD_WAIT_SECONDS ignored (DOCKER_NESTED is not 1)" >&2;) \
	$(if $(and $(filter-out command line makeflags unverifiable,$(_WS_ORIGIN)),$(WORKSPACE)),echo "run: WORKSPACE from the environment or a makefile is ignored (CI tools export one); pass it on the make command line" >&2;) \
	$(if $(filter makeflags,$(_WS_ORIGIN)),echo "run: WORKSPACE is ignored: its value is not an assignment on this make's command line (MAKEFLAGS in the environment, a parent make, or an option argument set it, or it is a := value make expanded); pass it as WORKSPACE=<dir> on the command line" >&2;) \
	$(if $(filter unverifiable,$(_WS_ORIGIN)),echo "run: WORKSPACE is ignored: cannot read make's command line (/proc, Linux only) to tell it from MAKEFLAGS" >&2;) \
	if [ -n "$$wsr" ]; then \
		printf 'run: WORKSPACE: the container can write %s, including .git/hooks and .git/config: code put there runs as you on the host the next time you use git or make in it\n' "$$wsr" >&2; \
		wsuid="$$(stat -c %u -- "$$wsr" 2>/dev/null || true)"; \
		if [ "$$wsuid" != "$$rt_uid" ]; then printf 'run: WORKSPACE: owned by uid %s but the image user is uid %s: it may not be able to write there, and what it writes is owned by uid %s on the host; build a matching image: make build-$(_RUN_IMG) USER_UID=$$(id -u) USER_GID=$$(id -g)\n' "$${wsuid:-?}" "$$rt_uid" "$$rt_uid" >&2; fi; \
		case "$$secopts" in *name=rootless*|*name=userns*) echo "run: WORKSPACE: the Docker engine is rootless or userns-remapped: the project looks root-owned inside the container and the image user may not be able to write it" >&2 ;; esac; \
	fi; \
	if [ -n "$$wsr" ] && [ "$$(realpath -e -- "$$ws" 2>/dev/null || true)" != "$$wsr" ]; then \
		echo 'ERROR: WORKSPACE: now resolves to another directory than the one checked (a symlink changed); run again' >&2; exit 1; fi; \
	docker run -it --rm --tmpfs "/run/docker-ubuntu:uid=$$rt_uid,gid=$$rt_gid,mode=0700,size=16m" $(RUN_CREDS) "$${m[@]}" "$${o[@]}" $(2) "$$rt_id" bash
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

#check-env: @ Check that docker is installed and that .env/.env.example are valid .env data and set no secret
check-env:
	@printf "\xE2\x9C\x94 "
	$(DOCKER_EXISTS)
	@echo ""
	@for f in $(call _shq,$(ROOT).env) $(call _shq,$(ROOT).env.example); do \
		[ -f "$$f" ] || continue; \
		if grep -nE '^[[:space:]]*([^#=]*:[[:space:]]*)?((export|override|private|define)[[:space:]]+)*($(subst $(space),|,$(strip $(SECRET_VARS))))([[:space:]]*(:{1,3}|[?+!])?=|[[:space:]]*$$)' "$$f" >/dev/null; then \
			echo "ERROR: $$f sets a secret ($(subst $(space),$(comma) ,$(strip $(SECRET_VARS)))): secrets come from the shell env only (a .env line clobbers the exported value and puts the secret in a make variable)"; exit 1; \
		fi; \
	done
	@# Both files must parse as .env data (the same loader, ROOT-anchored path and ENV_SPEC make itself uses).
	@for f in $(call _shq,$(ROOT).env.example) $(call _shq,$(ROOT).env); do \
		[ ! -e "$$f" ] || bash $(call _shq,$(ROOT)scripts/env-load.sh) "$$f" $(ENV_SPEC) >/dev/null || exit 1; \
	done

#check-host-paths: @ Fail when a host path run-* mounts has whitespace or a glob character
check-host-paths:
	@$(if $(_BAD_HOST_PATHS),printf '%s\n' 'ERROR: $(_BAD_HOST_PATHS): a host path for run-* may not contain whitespace or a glob character (* ? [): make'\''s $$(wildcard) would skip the mount or pass the pattern to docker unexpanded; move/rename the file' >&2; exit 1,:)

#check-registry: @ Fail unless the registry owner (derived from the origin remote) is usable
# The value reaches the shell only _shq-quoted (one literal word: a backtick, `$(...)`
# or quote in it is data, never code) and is validated from that copy; the error
# prints it with printf %q, never pasted into the message text.
check-registry:
	@o=$(call _shq,$(REGISTRY_OWNER)); \
	[ -n "$$o" ] || { echo "ERROR: REGISTRY_OWNER is empty: no GitHub 'origin' remote to derive it from. Pass it: make <target> REGISTRY_OWNER=<github-owner>"; exit 1; }; \
	[[ $$o =~ ^[a-z0-9][a-z0-9-]*$$ ]] || { printf 'ERROR: REGISTRY_OWNER %q is not a valid lowercase GHCR namespace\n' "$$o"; exit 1; }

#login: @ Log in to GHCR (needs GITHUB_PAT with write:packages, exported in the shell)
login: check-env check-registry
	@[ -n $(call _shq,$(REGISTRY_USER)) ] || { echo "ERROR: set GITHUB_USER (or REGISTRY_USER) to the token's GitHub login"; exit 1; }
	@# No `gh auth token` fallback: that token has no write:packages, and logging in with it
	@# would replace a working GHCR credential in ~/.docker/config.json. Piped, never argv.
	@[ -n "$${GITHUB_PAT:-}" ] || { echo "ERROR: export GITHUB_PAT (a PAT with write:packages) to log in to "$(call _shq,$(IMAGE_REGISTRY)); exit 1; }
	@printf '%s' "$$GITHUB_PAT" | docker login $(call _shq,$(IMAGE_REGISTRY)) -u $(call _shq,$(REGISTRY_USER)) --password-stdin

#lint: @ Lint Dockerfiles (hadolint) + script +x check + check-dotnet-support fixtures + image wiring (+ its fixture tests) + smoke dr wrapper + retry helper/pull/push/publish/trivy-install fixtures + network-retry declarations (+ its fixture tests) + apt-retry loop (+ its fixture tests) (offline)
lint: check-env lint-scripts-exec check-env-test check-dotnet-support-test check-image-wiring-test check-image-wiring check-smoke-dr retry-test docker-pull-retry-test docker-push-retry-test install-tool-test check-net-retry-test check-net-retry check-apt-retry-test check-apt-retry
	@FILES="$$(git ls-files '*Dockerfile')"; \
		N=$$(printf '%s\n' "$$FILES" | grep -c . || true); \
		if [ "$$N" -eq 0 ]; then echo "ERROR: lint found no tracked Dockerfiles"; exit 1; fi; \
		echo "hadolint: checked $$N Dockerfile(s):" $$FILES; \
		scripts/docker-pull-retry.sh $(call _shq,$(HADOLINT_IMAGE)) || exit 1; \
		docker run --rm --pull never --network none -v "$(CURDIR)":/repo:ro -w /repo $(call _shq,$(HADOLINT_IMAGE)) \
			hadolint --config .hadolint.yaml $$FILES

#check-env-test: @ RED-prove the .env loader and make's own guards (secrets, switches, selectors, -e, precedence, help)
check-env-test:
	@scripts/check-env-test.sh

#actionlint: @ Lint GitHub Actions workflows (actionlint + bundled shellcheck)
actionlint: check-env
	@scripts/docker-pull-retry.sh $(call _shq,$(ACTIONLINT_IMAGE))
	@docker run --rm --pull never --network none -v "$(CURDIR)":/repo:ro -w /repo $(call _shq,$(ACTIONLINT_IMAGE)) -color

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
	@scripts/docker-pull-retry.sh $(call _shq,$(RENOVATE_IMAGE))
	@docker run --rm --pull never --network none -v "$(CURDIR)":/repo:ro -w /repo --entrypoint renovate-config-validator \
		$(call _shq,$(RENOVATE_IMAGE)) --strict

#smoke-image: @ Smoke-test an already-built image (IMG=... MANIFESTS=...)
smoke-image: check-env
	@if [ -z $(call _shq,$(IMG)) ] || [ -z "$(MANIFESTS)" ]; then \
		echo 'usage: make smoke-image IMG=<image> MANIFESTS="base/.mise.toml [java/.mise.toml]"'; exit 2; fi
	@./scripts/smoke-image.sh $(call _shq,$(IMG)) $(MANIFESTS)

#smoke-base: @ Run every base mise tool inside the built base image and check its pinned version
smoke-base: build-base
	@$(MAKE) --no-print-directory smoke-image IMG=$(call _shq_mk,$(IMAGE_NAME)) MANIFESTS="base/.mise.toml"

#smoke-java: @ Same check for the java image (base + java tools)
smoke-java: build-java
	@$(MAKE) --no-print-directory smoke-image IMG=$(call _shq_mk,$(IMAGE_JAVA_NAME)) MANIFESTS="base/.mise.toml java/.mise.toml"

#smoke-go: @ Same check for the go image (base + go tools)
smoke-go: build-go
	@$(MAKE) --no-print-directory smoke-image IMG=$(call _shq_mk,$(IMAGE_GO_NAME)) MANIFESTS="base/.mise.toml go/.mise.toml"

#smoke-dotnet: @ Same check for the dotnet image (base + every pinned .NET SDK + default = newest)
smoke-dotnet: build-dotnet
	@$(MAKE) --no-print-directory smoke-image IMG=$(call _shq_mk,$(IMAGE_DOTNET_NAME)) MANIFESTS="base/.mise.toml dotnet/.mise.toml"

#check-dotnet-support: @ Fail when the pinned .NET lines differ from Microsoft's supported set (MODE=--pr: new GA line only warns)
check-dotnet-support:
	@./scripts/check-dotnet-support.sh $(MODE)

#check-image-wiring: @ Fail if an image dir (*/.mise.toml) lacks its smoke-DIR target (in ci), CI smoke step, images paths-filter entry, or a needed check=skip=InvalidDefaultArgInFrom in its Dockerfile's leading directive block (part of lint)
check-image-wiring:
	@./scripts/check-image-wiring.sh

#check-image-wiring-test: @ Offline fixture tests for check-image-wiring's directive arm (BuildKit directive grammar, required-ness, file states, end to end; part of lint)
check-image-wiring-test:
	@./scripts/check-image-wiring-test.sh

#check-smoke-dr: @ Fail if scripts/smoke-image.sh starts a container without its labelled dr wrapper (part of lint)
check-smoke-dr:
	@./scripts/check-smoke-dr.sh

#docker-pull-retry-test: @ Offline fixture tests for scripts/docker-pull-retry.sh (stub docker: retry count, last error, present image, usage; part of lint)
docker-pull-retry-test:
	@./scripts/docker-pull-retry-test.sh

#retry-test: @ Offline fixture tests for scripts/retry.sh (attempts, waits, permanent/expected answers, --stdout, per-attempt timeout, ::warning annotations, knobs; part of lint)
retry-test:
	@./scripts/retry-test.sh

#docker-push-retry-test: @ Offline fixture tests for scripts/docker-push-retry.sh and scripts/publish-image.sh (digest line, retries, idempotent publish, base reuse; part of lint)
docker-push-retry-test:
	@./scripts/docker-push-retry-test.sh

#install-tool-test: @ Offline fixture tests for scripts/install-tool.sh (trivy + cosign: checksum, version, signature verify, curl retry flags; file:// release; part of lint)
install-tool-test:
	@./scripts/install-tool-test.sh

#check-net-retry: @ Fail if a workflow step lacks its first-line net: declaration, a retry-helper step calls no helper, a trivy-action step skips the retried install, or a Makefile recipe runs a bare docker push (part of lint)
check-net-retry:
	@./scripts/check-net-retry.sh

#check-net-retry-test: @ Offline fixture tests for check-net-retry (every fail arm, the real tree with one protection removed, corpus starvation; part of lint)
check-net-retry-test:
	@./scripts/check-net-retry-test.sh

#check-apt-retry: @ Fail if a Dockerfile RUN runs apt/aptitude/add-apt-repository (sudo, options, abs paths) or get.docker.com outside the base/build/apt-retry.sh loop, or lacks --no-install-recommends / the lists rm / pipefail (part of lint)
check-apt-retry:
	@./scripts/check-apt-retry.sh

#check-apt-retry-test: @ Offline fixture tests for check-apt-retry (every pass/fail/refuse arm + the real tree reverted; part of lint)
check-apt-retry-test:
	@./scripts/check-apt-retry-test.sh

#apt-retry-test: @ Behaviour-test the apt-retry helper against a fake broken mirror (local only: CI does not run it; needs docker --network host, python3, gpg, dpkg-deb)
apt-retry-test: check-env
	@./scripts/apt-retry-test.sh

#check-dotnet-support-test: @ Offline fixture tests for check-dotnet-support (every pass/fail arm; part of lint)
check-dotnet-support-test:
	@./scripts/check-dotnet-support-test.sh

#smoke-red: @ RED-prove the smoke check on throwaway broken images (needs base + java + dotnet built)
smoke-red: check-env
	@./scripts/smoke-red-test.sh $(call _shq,$(IMAGE_NAME)) $(call _shq,$(IMAGE_JAVA_NAME)) $(call _shq,$(IMAGE_DOTNET_NAME))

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
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) --build-arg USER_UID=$(call _shq,$(USER_UID)) --build-arg USER_GID=$(call _shq,$(USER_GID)) --build-arg USER_NAME=$(call _shq,$(USER_NAME)) -t $(call _shq,$(IMAGE_INLINE_CACHE_NAME)) ./base
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_INLINE_CACHE_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_INLINE_CACHE_NAME))

#build-base: @ Build base image
build-base: check-env check-registry
	@docker build --build-arg IMAGE_LABEL=$(IMAGE) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) --build-arg USER_UID=$(call _shq,$(USER_UID)) --build-arg USER_GID=$(call _shq,$(USER_GID)) --build-arg USER_NAME=$(call _shq,$(USER_NAME)) -t $(call _shq,$(IMAGE_NAME)) ./base

#run-base: @ Run base image (WORKSPACE=/abs/dir opens that project; opt-ins: DOCKER_SOCKET=1 PODMAN_SOCKET=1 DOCKER_NESTED=1 PODMAN_NESTED=1; README "Containers inside a dev container")
run-base: check-env check-registry check-host-paths
	$(call run-image,$(IMAGE_NAME))

#push-base: @ Push base image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-base: check-local-push login build-base
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_NAME))

#delete-base: @ Delete base image locally
delete-base: check-env
	@$(call _rmi_ref,$(IMAGE_NAME))
	@$(call _rmi_label,$(IMAGE))
	@$(call _rmi_ref,$(IMAGE_INLINE_CACHE_NAME))

#build-java-inline-cache: @ Build remote cache for the java dev image
build-java-inline-cache: check-local-push check-env build-base login
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_JAVA) --build-arg BASE_IMAGE=$(call _shq,$(BASE_IMAGE)) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) -t $(call _shq,$(IMAGE_JAVA_INLINE_CACHE_NAME)) ./java
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_JAVA_INLINE_CACHE_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_JAVA_INLINE_CACHE_NAME))

#build-java: @ Build java dev image
build-java: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_JAVA) --build-arg BASE_IMAGE=$(call _shq,$(BASE_IMAGE)) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) -t $(call _shq,$(IMAGE_JAVA_NAME)) ./java

#run-java: @ Run java dev image (WORKSPACE=/abs/dir opens that project; container opt-ins as run-base)
run-java: check-env check-registry check-host-paths
	$(call run-image,$(IMAGE_JAVA_NAME))

#push-java: @ Push java dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-java: check-local-push login build-java
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_JAVA_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_JAVA_NAME))

#delete-java: @ Delete java dev image locally
delete-java: check-env
	@$(call _rmi_ref,$(IMAGE_JAVA_NAME))
	@$(call _rmi_label,$(IMAGE_JAVA))
	@$(call _rmi_ref,$(IMAGE_JAVA_INLINE_CACHE_NAME))

#build-dotnet-inline-cache: @ Build remote cache for the dotnet dev image
build-dotnet-inline-cache: check-local-push check-env build-base login
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_DOTNET) --build-arg BASE_IMAGE=$(call _shq,$(BASE_IMAGE)) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) -t $(call _shq,$(IMAGE_DOTNET_INLINE_CACHE_NAME)) ./dotnet
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_DOTNET_INLINE_CACHE_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_DOTNET_INLINE_CACHE_NAME))

#build-dotnet: @ Build dotnet dev image (supported .NET SDK lines, default = newest)
build-dotnet: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_DOTNET) --build-arg BASE_IMAGE=$(call _shq,$(BASE_IMAGE)) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) -t $(call _shq,$(IMAGE_DOTNET_NAME)) ./dotnet

#run-dotnet: @ Run dotnet dev image (WORKSPACE=/abs/dir opens that project; container opt-ins as run-base)
run-dotnet: check-env check-registry check-host-paths
	$(call run-image,$(IMAGE_DOTNET_NAME))

#push-dotnet: @ Push dotnet dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-dotnet: check-local-push login build-dotnet
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_DOTNET_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_DOTNET_NAME))

#delete-dotnet: @ Delete dotnet dev image locally
delete-dotnet: check-env
	@$(call _rmi_ref,$(IMAGE_DOTNET_NAME))
	@$(call _rmi_label,$(IMAGE_DOTNET))
	@$(call _rmi_ref,$(IMAGE_DOTNET_INLINE_CACHE_NAME))

#build-go-inline-cache: @ Build remote cache for the go dev image
build-go-inline-cache: check-local-push check-env build-base login
	@docker build --build-arg BUILDKIT_INLINE_CACHE=1 --build-arg IMAGE_LABEL=$(IMAGE_GO) --build-arg BASE_IMAGE=$(call _shq,$(BASE_IMAGE)) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) -t $(call _shq,$(IMAGE_GO_INLINE_CACHE_NAME)) ./go
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_GO_INLINE_CACHE_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_GO_INLINE_CACHE_NAME))

#build-go: @ Build go dev image (no secrets — image is credential-free)
build-go: check-env build-base
	@docker build --build-arg IMAGE_LABEL=$(IMAGE_GO) --build-arg BASE_IMAGE=$(call _shq,$(BASE_IMAGE)) --build-arg UBUNTU_VERSION=$(call _shq,$(UBUNTU_VERSION)) -t $(call _shq,$(IMAGE_GO_NAME)) ./go

#run-go: @ Run go dev image (WORKSPACE=/abs/dir opens that project; container opt-ins as run-base; no Docker socket unless DOCKER_SOCKET=1)
run-go: check-env check-registry check-host-paths
	$(call run-image,$(IMAGE_GO_NAME),$(if $(GOPRIVATE),-e GOPRIVATE))

#push-go: @ Push go dev image (CI publishes; local push needs ALLOW_LOCAL_PUSH=1 and a clean image)
push-go: check-local-push login build-go
	@./scripts/check-public-image.sh --secrets $(call _shq,$(IMAGE_GO_NAME))
	@./scripts/docker-push-retry.sh $(call _shq,$(IMAGE_GO_NAME))

#delete-go: @ Delete go dev image locally
delete-go: check-env
	@$(call _rmi_ref,$(IMAGE_GO_NAME))
	@$(call _rmi_label,$(IMAGE_GO))
	@$(call _rmi_ref,$(IMAGE_GO_INLINE_CACHE_NAME))

#build-all: @ Build base + go + java + dotnet images
build-all: check-env build-base build-go build-java build-dotnet

#check-local-push: @ Refuse a local publish unless ALLOW_LOCAL_PUSH=1 (CI is the publishing path)
check-local-push:
	@[ "$${ALLOW_LOCAL_PUSH:-}" = "1" ] || { \
		echo "ERROR: $(subst $(space),/,$(PUBLISHED_IMAGES)) are published by CI (main.yml), which builds them with the"; \
		echo "       placeholder identity and gates them. A local push is blocked by default;"; \
		echo "       override with ALLOW_LOCAL_PUSH=1 (the image must still pass check-public-image)."; \
		exit 1; }

#build-push-all: @ Build and push the publishable images (base + java + dotnet + go)
build-push-all: check-env $(foreach i,$(PUBLISHED_IMAGES),build-$(i)-inline-cache build-$(i) push-$(i))

#cleanup: @ HOST-WIDE: this repo's images, then every <none> image, exited container, non-default bridge network, dangling volume, then builder prune -af
cleanup: delete-go delete-dotnet delete-java delete-base
	@# Each list is read when the recipe runs: untagged <none> images, exited
	@# containers, user-defined bridge networks, dangling volumes; then the build cache.
	@ids="$$(docker images | awk '/<none>/ {print $$3}')"; [ -z "$$ids" ] || docker rmi -f $$ids
	@ids="$$(docker ps -qa --no-trunc --filter 'status=exited')"; [ -z "$$ids" ] || docker rm $$ids
	@ids="$$(docker network ls | awk '$$3 == "bridge" && $$2 != "bridge" { print $$1 }')"; [ -z "$$ids" ] || docker network rm -q $$ids
	@ids="$$(docker volume ls -qf dangling=true)"; [ -z "$$ids" ] || docker volume rm $$ids
	@docker builder prune -af

.PHONY: help check-env check-registry check-host-paths check-local-push login lint actionlint lint-scripts-exec check-env-test ci renovate-validate smoke-image smoke-base smoke-java smoke-go smoke-dotnet smoke-red check-dotnet-support check-dotnet-support-test check-image-wiring check-image-wiring-test check-smoke-dr retry-test docker-pull-retry-test docker-push-retry-test install-tool-test check-net-retry check-net-retry-test check-apt-retry check-apt-retry-test apt-retry-test \
	build-base-inline-cache build-base run-base push-base delete-base \
	build-java-inline-cache build-java run-java push-java delete-java \
	build-go-inline-cache build-go run-go push-go delete-go \
	build-dotnet-inline-cache build-dotnet run-dotnet push-dotnet delete-dotnet \
	build-all build-push-all cleanup
