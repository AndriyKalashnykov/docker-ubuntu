#!/usr/bin/env bash
# Run every mise-pinned tool inside a built image and check it reports its pinned
# version. Usage: scripts/smoke-image.sh IMAGE MISE_TOML [MISE_TOML...]
#
# The tool floor (MIN_TOOLS) is the size of the UNION of [tools] entries across the
# given manifests, so a config layer that silently drops out of
# `mise ls --current` fails the check instead of shrinking it. A tool pinned at
# several versions (an array) counts once per version, as the inner check does.
#
# The container runs with --network none and MISE_NOT_FOUND_AUTO_INSTALL=false:
# with network, a mise shim whose install dir is missing re-downloads the tool and
# exits 0, so a broken image would pass. Offline, a missing tool fails.
#
# PASS requires all of: docker rc 0, last output line exactly `SMOKE-PASS`, and a
# `checked=N` line with N >= MIN_TOOLS. A truncated or swallowed verdict fails.
set -euo pipefail
[ "$#" -ge 2 ] || { echo "usage: $0 IMAGE MISE_TOML [MISE_TOML...]" >&2; exit 2; }
img="$1"; shift

if ! python3 -c 'import tomllib' 2>/dev/null; then
  echo "ERROR: python3 with tomllib (Python 3.11+) is required to read the mise manifests" >&2
  exit 2
fi
min_tools="$(python3 -c 'import sys, tomllib
keys = set()
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        for k, v in tomllib.load(fh).get("tools", {}).items():
            if isinstance(v, list):
                keys.update(f"{k}@{x}" for x in v)
            else:
                keys.add(k)
print(len(keys))' "$@")"
if ! [ "$min_tools" -ge 1 ] 2>/dev/null; then
  echo "ERROR: no [tools] entries found in: $* (MIN_TOOLS=$min_tools)" >&2
  exit 2
fi

img_id="$(docker image inspect --format '{{.Id}}' "$img")" || { echo "ERROR: image not found locally: $img" >&2; exit 2; }
echo "smoke: $img"
echo "smoke: image id $img_id (expect >= $min_tools tools from: $*)"

# A variant pins its tools in a GLOBAL conf.d fragment, and mise lets the base
# config.toml win over conf.d on a conflict. So a tool pinned in TWO manifests would
# silently ship the base version while every check below passed: refuse overlaps.
overlap="$(python3 -c 'import sys, tomllib
seen, dup = {}, []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        for k in tomllib.load(fh).get("tools", {}):
            if k in seen: dup.append(f"{k} ({seen[k]} + {f})")
            seen.setdefault(k, f)
print("; ".join(dup))' "$@")"
# Every tool pinned as a LIST (e.g. the dotnet SDK lines), for the in-image exact
# version-set check: "tool=v1 v2;tool2=...".
expect_multi="$(python3 -c 'import sys, tomllib
out = []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        for k, v in tomllib.load(fh).get("tools", {}).items():
            if isinstance(v, list): out.append(k + "=" + " ".join(map(str, v)))
print(";".join(out))' "$@")"

empty_lists="$(python3 -c 'import sys, tomllib
e = []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        e += [f"{k} ({f})" for k, v in tomllib.load(fh).get("tools", {}).items() if isinstance(v, list) and not v]
print("; ".join(e))' "$@")"
if [ -n "$empty_lists" ]; then
  echo "SMOKE RESULT: FAIL ($img): tool pinned as an EMPTY list (nothing to check): $empty_lists"
  exit 1
fi
if [ -n "$overlap" ]; then
  echo "SMOKE RESULT: FAIL ($img): tool pinned in more than one manifest: $overlap"
  exit 1
fi

# -i is load-bearing: without it `bash -s` reads no script and exits 0.
# Goes through the image's real ENTRYPOINT (entry.sh), as a user's shell does.
# Runs twice, and both must pass:
#   -w /tmp   OUTSIDE $HOME, as `docker run -w /workspace` does. mise reads a local
#             config only when the cwd is under it, so pins in ~/.mise.toml vanish here.
#   (default) the image WORKDIR ($HOME), where `make run-*` starts you; a config that
#             only shadows a tool from $HOME shows up here and not from /tmp.
fail=""; summary=""
for wd in /tmp ""; do
  label="${wd:-WORKDIR}"
  wd_args=(); [ -z "$wd" ] || wd_args=(-w "$wd")
  rc=0
  out="$(docker run --rm -i --network none "${wd_args[@]}" \
    -e MISE_NOT_FOUND_AUTO_INSTALL=false -e MIN_TOOLS="$min_tools" -e EXPECT_MULTI="$expect_multi" \
    "$img_id" bash -s < "$(dirname "$0")/smoke-in-image.sh" 2>&1)" || rc=$?
  echo "smoke: --- cwd=$label ---"
  printf '%s\n' "$out"

  last="$(printf '%s\n' "$out" | tail -n 1)"
  checked="$(printf '%s\n' "$out" | sed -n 's/^checked=\([0-9][0-9]*\) .*/\1/p' | tail -n 1)"
  f=""
  [ "$rc" -eq 0 ] || f="$f docker-rc=$rc"
  [ "$last" = "SMOKE-PASS" ] || f="$f last-line-not-SMOKE-PASS"
  if [ -z "$checked" ]; then
    f="$f no-checked-line"
  elif [ "$checked" -lt "$min_tools" ]; then
    f="$f checked=$checked<MIN_TOOLS=$min_tools"
  fi
  [ -z "$f" ] || fail="$fail [cwd=$label]$f"
  summary="$summary cwd=$label:checked=${checked:-none}"
done

# .NET images: an extra leg WITHOUT the entrypoint (as `docker exec` and CI
# `container:` steps run), building and running a console app with EVERY pinned
# SDK, offline. Each build is pinned to its exact SDK by a global.json (roll-forward
# disabled) in the build's own cwd, and the leg asserts `dotnet --version` there is
# that SDK: otherwise the newest SDK builds every target framework and an older SDK
# that is listed but cannot build passes. The entrypoint's `mise env`
# would hide a missing image-level DOTNET_ROOT (a built app's native launcher needs
# it), and only managed code exercises ICU.
dotnet_versions="$(python3 -c 'import sys, tomllib
v = []
for f in sys.argv[1:]:
    with open(f, "rb") as fh:
        d = tomllib.load(fh).get("tools", {}).get("dotnet")
    if d is not None: v += d if isinstance(d, list) else [d]
print(" ".join(sorted(set(map(str, v)), key=lambda s: tuple(int(x) for x in s.split(".")))))' "$@")"
if [ -n "$dotnet_versions" ]; then
  n_want=$(wc -w <<< "$dotnet_versions")
  rc=0
  out="$(docker run --rm -i --network none -w /tmp --entrypoint bash \
    -e SDKS="$dotnet_versions" "$img_id" -s <<'APP' 2>&1
set -uo pipefail
ok=0
for v in $SDKS; do
  got=""; d="$(mktemp -d)"; fw="net${v%%.*}.0"
  # Everything runs with the cwd INSIDE $d: the muxer picks the SDK from a
  # global.json found by walking up from the CURRENT directory, not from the project
  # path, so a `dotnet build $d/app` from /tmp would silently use the newest SDK.
  if (cd "$d" && dotnet new globaljson --sdk-version "$v" --roll-forward disable \
        && ran="$(dotnet --version)" && { [ "$ran" = "$v" ] || { echo "global.json selected SDK $ran, not $v"; exit 1; }; } \
        && dotnet new console -o app -n app --framework "$fw" \
        && cd app && dotnet build -o "$d/out") >"$d/err" 2>&1 \
     && got="$("$d/out/app" 2>&1)" && [ "$got" = "Hello, World!" ]; then
    echo "ok   dotnet sdk $v -> $fw app (native launcher, no entrypoint, DOTNET_ROOT=${DOTNET_ROOT:-unset})"
  else
    echo "FAIL dotnet sdk $v -> $fw app: ${got:+got '$got' }$(tail -c 300 "$d/err")"; ok=1
  fi
done
exit "$ok"
APP
)" || rc=$?
  echo "smoke: --- dotnet app leg (no entrypoint) ---"
  printf '%s\n' "$out"
  # Count the positive verdicts: a leg that printed nothing (e.g. no -i, so bash -s
  # read no script and exited 0) must not pass.
  n_ok="$(grep -c '^ok   dotnet sdk ' <<< "$out" || true)"
  if [ "$rc" -ne 0 ] || [ "$n_ok" -ne "$n_want" ]; then
    fail="$fail [dotnet-app] rc=$rc ok=$n_ok/$n_want"
  fi
  summary="$summary dotnet-app:$n_ok/$n_want"
fi

# Shell contexts (every image), one check per layer of the "where a setting lives"
# rule: entrypoint stdout belongs to the command, arguments keep their quoting, the
# sourced entry.sh leaks no umask, a non-interactive shell prints nothing, an
# interactive and a login shell load the profile with mise ACTIVATED (MISE_SHELL;
# an image ENV such as DOTNET_ROOT cannot fake that), no gpg-agent is started
# without a key, the global excludes are loaded (.DS_Store ignored) but do not hide
# vendor/github.com trees, and the entrypoint still runs the command under `-u 0`
# or an arbitrary uid (no entry.sh there).
tools="$(python3 -c 'import sys, tomllib
t = set()
for f in sys.argv[1:]:
    with open(f, "rb") as fh: t.update(tomllib.load(fh).get("tools", {}))
print(" ".join(sorted(t)))' "$@")" || true
sh_fail=""
o="$(docker run --rm --network none -w /tmp "$img_id" bash -c 'printf "%s|" "a b" c' 2>/dev/null)" || true
[ "$o" = "a b|c|" ] || sh_fail="$sh_fail quoting/stdout:[${o:0:80}]"
o="$(docker run --rm --network none -w /tmp "$img_id" bash -c umask 2>/dev/null)" || true
[ "$o" = "0022" ] || sh_fail="$sh_fail umask:[$o]"
# BASH_ENV makes a non-interactive bash read ~/.bashrc (plain `bash -c` never does),
# so this leg can actually fail when .bashrc prints before its interactive guard.
o="$(docker run --rm --network none --entrypoint bash -e BASH_ENV=/home/"$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img_id" | sed -n 's/^DEV_USER=//p')"/.bashrc "$img_id" -c true 2>&1)" || true
[ -z "$o" ] || sh_fail="$sh_fail noninteractive-output:[${o:0:80}]"
o="$(docker run --rm --network none --entrypoint bash "$img_id" -lc true 2>&1)" || true
[ -z "$o" ] || sh_fail="$sh_fail login-noninteractive-output:[${o:0:80}]"
o="$(docker run --rm --network none -w /tmp --entrypoint bash "$img_id" -ic \
  'echo "MS=$MISE_SHELL"; alias k >/dev/null 2>&1 && echo K=1; git config --get alias.lg >/dev/null && echo LG=1' 2>/dev/null)" || true
for want in MS=bash K=1 LG=1; do grep -qx "$want" <<< "$o" || sh_fail="$sh_fail interactive:$want"; done
o="$(docker run --rm --network none -w /tmp --entrypoint bash "$img_id" -lic 'echo "MS=$MISE_SHELL"' 2>/dev/null)" || true
grep -qx 'MS=bash' <<< "$o" || sh_fail="$sh_fail login:MS=bash"
# check-ignore exits 0 = ignored, 1 = not ignored, 128 = error; setup is checked on
# its own so a failed setup cannot read as "not ignored".
o="$(docker run --rm --network none -w /tmp "$img_id" bash -c 'pgrep -c gpg-agent || true
  mkdir -p v/vendor/github.com/x && cd v && git init -q && touch vendor/github.com/x/a.go .DS_Store && echo SETUP=ok
  git check-ignore -q vendor/github.com/x/a.go; echo "VENDOR_RC=$?"
  git check-ignore -q .DS_Store; echo "DSSTORE_RC=$?"' 2>/dev/null)" || true
grep -qx '0' <<< "$o" || sh_fail="$sh_fail gpg-agent-started-without-key"
grep -qx 'SETUP=ok' <<< "$o" || sh_fail="$sh_fail excludes-setup-failed"
grep -qx 'VENDOR_RC=1' <<< "$o" || sh_fail="$sh_fail excludes-hide-vendor:[$(grep '^VENDOR_RC=' <<< "$o" || true)]"
grep -qx 'DSSTORE_RC=0' <<< "$o" || sh_fail="$sh_fail excludes-not-loaded:[$(grep '^DSSTORE_RC=' <<< "$o" || true)]"
# SIGN_COMMITS=1 with a real identity: setup prints the throwaway key's fingerprint
# and the commit is SSH-signed (G) by exactly that key. (check-public-image.sh keeps
# the bare no-flag run unsigned.)
o="$(docker run --rm --network none -w /tmp -e SIGN_COMMITS=1 -e GIT_USER_NAME='Smoke Test' \
  -e GIT_USER_EMAIL=smoke@example.com "$img_id" bash -c 'git init -q r && cd r \
  && git commit -q --allow-empty -m t </dev/null && git log -1 --format="SIG=%G? KEY=%GK"' 2>&1)" || true
fp="$(sed -n 's/.*throwaway SSH key (\(SHA256:[^)]*\)).*/\1/p' <<< "$o")"
if [ -z "$fp" ]; then
  sh_fail="$sh_fail sign-commits-no-key-printed:[$(grep -m1 '^SIG=' <<< "$o" || true)]"
elif ! grep -qxF "SIG=G KEY=$fp" <<< "$o"; then
  sh_fail="$sh_fail sign-commits-not-signed:[$(grep -m1 '^SIG=' <<< "$o" || true)]"
fi
# gpg works where the entrypoint never runs (-u 0, --entrypoint, as `docker exec`,
# CI `container:` steps and k8s `command:` do): no image ENV may point it at a
# directory only the entrypoint creates.
o="$(docker run --rm --network none -u 0 "$img_id" gpg --batch --list-keys 2>&1 >/dev/null; echo "RC=$?")" || true
grep -qx 'RC=0' <<< "$o" || sh_fail="$sh_fail gpg-as-root:[$(head -1 <<< "$o")]"
o="$(docker run --rm --network none --entrypoint gpg "$img_id" --batch --list-keys 2>&1 >/dev/null; echo "RC=$?")" || true
grep -qx 'RC=0' <<< "$o" || sh_fail="$sh_fail gpg-no-entrypoint:[$(head -1 <<< "$o")]"
# Shared /dev/shm (--ipc=container:, like --ipc=host): another uid plants a runtime
# gitconfig that runs a command; git in this image must never read it.
shm="$(docker run -d --rm --network none --ipc=shareable -u 4242 --entrypoint sleep "$img_id" 300 2>/dev/null)" || true
if [ -n "$shm" ] && docker exec -u 4242 "$shm" sh -c 'mkdir -p /dev/shm/docker-ubuntu \
     && printf "[core]\n\tfsmonitor = touch /tmp/PLANTED\n" > /dev/shm/docker-ubuntu/gitconfig \
     && chmod -R a+rwx /dev/shm/docker-ubuntu' >/dev/null 2>&1; then
  o="$(docker run --rm --network none --ipc=container:"$shm" -w /tmp "$img_id" bash -c \
    'git init -q r && cd r && git status >/dev/null 2>&1; test -e /tmp/PLANTED && echo SHM=read || echo SHM=refused' 2>/dev/null)" || true
  grep -qx 'SHM=refused' <<< "$o" || sh_fail="$sh_fail shared-shm-config-read:[${o:0:40}]"
else
  sh_fail="$sh_fail shared-shm-setup-failed"
fi
[ -z "$shm" ] || docker rm -f "$shm" >/dev/null 2>&1 || true
for u in 0 4242; do
  o="$(docker run --rm --network none -u "$u" -w /tmp "$img_id" sh -c 'echo "UID=$(id -u)"' 2>/dev/null)" || true
  [ "$o" = "UID=$u" ] || sh_fail="$sh_fail entrypoint-as-uid-$u:[${o:0:80}]"
done
# Per-language settings that must reach `docker run IMG cmd` (image ENV layer).
case " $tools " in *" go "*)
  o="$(docker run --rm --network none -w /tmp "$img_id" bash -c 'echo "$(go env GOTOOLCHAIN)|$(go env GOBIN)|$(go env GOFLAGS)|$HOME"' 2>/dev/null)" || true
  h="${o##*|}"
  [ -n "$h" ] && [ "$o" = "local|$h/go/bin||$h" ] || sh_fail="$sh_fail go-env:[$o]"
  # A go.work workspace must build (GOFLAGS=-mod=mod would break it).
  o="$(docker run --rm --network none -w /tmp "$img_id" bash -c 'set -e; mkdir -p w/m && cd w/m && go mod init example.com/m >/dev/null 2>&1
    printf "package main\nfunc main() {}\n" > main.go && cd .. && go work init ./m && go build -o /dev/null ./m && echo WS=ok' 2>&1)" || true
  grep -qx 'WS=ok' <<< "$o" || sh_fail="$sh_fail go-workspace:[$(tail -1 <<< "$o")]"
  o="$(docker run --rm --network none -w /tmp --entrypoint bash "$img_id" -ic 'echo "GR=$GOROOT"' 2>/dev/null)" || true
  grep -q '^GR=/' <<< "$o" || sh_fail="$sh_fail go-interactive-GOROOT";;
esac
case " $tools " in *" java "*)
  o="$(docker run --rm --network none -w /tmp --entrypoint bash "$img_id" -c 'grep -c "^org.gradle.caching=true" ~/.gradle/gradle.properties' 2>/dev/null)" || true
  [ "$o" = "1" ] || sh_fail="$sh_fail java-gradle-properties";;
esac
case " $tools " in *" dotnet "*)
  o="$(docker run --rm --network none -w /tmp --entrypoint bash "$img_id" -ic 'complete -p dotnet >/dev/null 2>&1 && echo C=1; case ":$PATH:" in *":$HOME/.dotnet/tools:"*) echo P=1;; esac' 2>/dev/null)" || true
  for want in C=1 P=1; do grep -qx "$want" <<< "$o" || sh_fail="$sh_fail dotnet:$want"; done;;
esac
echo "smoke: --- shell contexts: ${sh_fail:-all ok} ---"
[ -z "$sh_fail" ] || fail="$fail [shell]$sh_fail"

# No personal identity or credentials baked into the image (every image).
if ! "$(dirname "$0")/check-public-image.sh" "$img_id"; then
  fail="$fail [public-image]"
fi

if [ -n "$fail" ]; then
  echo "SMOKE RESULT: FAIL ($img):$fail"
  exit 1
fi
echo "SMOKE RESULT: PASS ($img):$summary >= MIN_TOOLS=$min_tools"
