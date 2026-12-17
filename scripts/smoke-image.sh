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
# shellcheck disable=SC2016  # the single-quoted bodies run in the container shell, not here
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

# The image user (base records it as ENV). The CONFIGURED arm of the runtime legs
# mounts the private tmpfs exactly as `make run-*` does, owned by that uid/gid.
dev_env="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img_id")"
dev_user="$(sed -n 's/^DEV_USER=//p' <<< "$dev_env" | head -n1)"
dev_uid="$(sed -n 's/^DEV_UID=//p' <<< "$dev_env" | head -n1)"
dev_gid="$(sed -n 's/^DEV_GID=//p' <<< "$dev_env" | head -n1)"
RTMNT=(--tmpfs "/run/docker-ubuntu:uid=$dev_uid,gid=$dev_gid,mode=0700,size=16m")
# Every container/volume the legs below start carries this label; the trap removes
# them on success, failure and interrupt (detached ones are not --rm).
smoke_label="docker-ubuntu-smoke=$$-${RANDOM}"
# The one image a leg builds (refuse leg (g)), removed by this TAG (never by id).
derived_tag="docker-ubuntu-smoke-derived-$$-${RANDOM}:rtdir"
work="$(mktemp -d)"
cleanup() {
  docker ps -aq --filter "label=$smoke_label" 2>/dev/null | xargs -r docker rm -fv >/dev/null 2>&1 || true
  docker volume ls -q --filter "label=$smoke_label" 2>/dev/null | xargs -r docker volume rm -f >/dev/null 2>&1 || true
  if docker image inspect "$derived_tag" >/dev/null 2>&1; then docker rmi "$derived_tag" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
# EVERY container this script starts goes through dr, so the trap finds them by label;
# `make lint` (scripts/check-smoke-dr.sh) fails on a raw one. NOT covered: the 4
# unlabelled `docker run --rm` containers check-public-image.sh (called at the end)
# starts itself, so an interrupt during that step can still leave one behind.
dr() { docker run --label "$smoke_label" "$@"; }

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
  out="$(dr --rm -i --network none "${wd_args[@]}" \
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
  out="$(dr --rm -i --network none -w /tmp --entrypoint bash \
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
o="$(dr --rm --network none -w /tmp "$img_id" bash -c 'printf "%s|" "a b" c' 2>/dev/null)" || true
[ "$o" = "a b|c|" ] || sh_fail="$sh_fail quoting/stdout:[${o:0:80}]"
o="$(dr --rm --network none -w /tmp "$img_id" bash -c umask 2>/dev/null)" || true
[ "$o" = "0022" ] || sh_fail="$sh_fail umask:[$o]"
# BASH_ENV makes a non-interactive bash read ~/.bashrc (plain `bash -c` never does),
# so this leg can actually fail when .bashrc prints before its interactive guard.
o="$(dr --rm --network none --entrypoint bash -e BASH_ENV=/home/"$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img_id" | sed -n 's/^DEV_USER=//p')"/.bashrc "$img_id" -c true 2>&1)" || true
[ -z "$o" ] || sh_fail="$sh_fail noninteractive-output:[${o:0:80}]"
o="$(dr --rm --network none --entrypoint bash "$img_id" -lc true 2>&1)" || true
[ -z "$o" ] || sh_fail="$sh_fail login-noninteractive-output:[${o:0:80}]"
o="$(dr --rm --network none -w /tmp --entrypoint bash "$img_id" -ic \
  'echo "MS=$MISE_SHELL"; alias k >/dev/null 2>&1 && echo K=1; git config --get alias.lg >/dev/null && echo LG=1' 2>/dev/null)" || true
for want in MS=bash K=1 LG=1; do grep -qx "$want" <<< "$o" || sh_fail="$sh_fail interactive:$want"; done
o="$(dr --rm --network none -w /tmp --entrypoint bash "$img_id" -lic 'echo "MS=$MISE_SHELL"' 2>/dev/null)" || true
grep -qx 'MS=bash' <<< "$o" || sh_fail="$sh_fail login:MS=bash"
# check-ignore exits 0 = ignored, 1 = not ignored, 128 = error; setup is checked on
# its own so a failed setup cannot read as "not ignored".
o="$(dr --rm --network none -w /tmp "${RTMNT[@]}" "$img_id" bash -c 'pgrep -c gpg-agent || true
  mkdir -p v/vendor/github.com/x && cd v && git init -q && touch vendor/github.com/x/a.go .DS_Store && echo SETUP=ok
  git check-ignore -q vendor/github.com/x/a.go; echo "VENDOR_RC=$?"
  git check-ignore -q .DS_Store; echo "DSSTORE_RC=$?"' 2>/dev/null)" || true
grep -qx '0' <<< "$o" || sh_fail="$sh_fail gpg-agent-started-without-key"
grep -qx 'SETUP=ok' <<< "$o" || sh_fail="$sh_fail excludes-setup-failed"
grep -qx 'VENDOR_RC=1' <<< "$o" || sh_fail="$sh_fail excludes-hide-vendor:[$(grep '^VENDOR_RC=' <<< "$o" || true)]"
grep -qx 'DSSTORE_RC=0' <<< "$o" || sh_fail="$sh_fail excludes-not-loaded:[$(grep '^DSSTORE_RC=' <<< "$o" || true)]"
# --- Runtime credential legs (/run/docker-ubuntu). setup-credentials.sh writes
# secrets only to a private tmpfs that `make run-*` mounts; these legs run the
# CONFIGURED arm with that mount (as run-* does), the bare arm without it, and the
# hostile shapes around it. Each prints `smoke: leg NAME: ok|FAIL ...`; every
# FAIL detail also lands in the [shell] verdict. Every container and volume they
# create carries $smoke_label and is removed on exit, failure or interrupt.
HINT="--tmpfs /run/docker-ubuntu:uid=$dev_uid,gid=$dev_gid,mode=0700"
IDENT=(-e "GIT_USER_NAME=Smoke Test" -e GIT_USER_EMAIL=smoke@example.com)
legv() {   # legv NAME DETAILS (empty = ok)
  if [ -z "$2" ]; then echo "smoke: leg $1: ok"; else echo "smoke: leg $1: FAIL$2"; sh_fail="$sh_fail$2"; fi
}
# want LINE TOKEN: the output $o must contain LINE exactly, else TOKEN:[the line it had].
want() { grep -qxF -- "$1" <<< "$o" || lf="$lf $2:[$(grep -m1 -- "^${1%%=*}=" <<< "$o" || true)]"; }
# wait_ready CID: the entrypoint (and so setup) finished once `sleep` is PID 1.
wait_ready() {
  local _i
  for _i in $(seq 1 120); do : "$_i"
    if [ "$(docker exec "$1" cat /proc/1/comm 2>/dev/null || true)" = sleep ]; then return 0; fi
    sleep 0.5
  done
  return 1
}
if ! [[ "$dev_uid" =~ ^[0-9]+$ && "$dev_gid" =~ ^[0-9]+$ && -n "$dev_user" ]]; then
  legv runtime-legs " no-DEV_UID/DEV_GID/DEV_USER-in-image"
else
# A throwaway GPG key, generated offline at test time (no passphrase), mounted like
# make run-* mounts GPG_SECRET_KEY_FILE; plus a fake PAT and a fake password for the
# bare leg. 0644 so the image user can read them whatever the host uid.
o="$(dr --rm --network none --entrypoint bash "$img_id" -c 'export GNUPGHOME="$(mktemp -d)"
  gpg --batch --quiet --pinentry-mode loopback --passphrase "" --quick-gen-key "Smoke Test <smoke@example.com>" ed25519 sign never >/dev/null 2>&1 \
    && gpg --batch --armor --export-secret-keys' 2>/dev/null)" || true
printf '%s\n' "$o" > "$work/secret.key"
printf 'not-a-real-token\n' > "$work/pat"
printf 'not-a-real-password\n' > "$work/pw"
chmod 644 "$work/secret.key" "$work/pat" "$work/pw"
grep -q 'BEGIN PGP PRIVATE KEY BLOCK' "$work/secret.key" || legv gpg-keygen " gpg-test-key-not-generated"

# (a1) GPG signing from `docker exec` (no entrypoint, no GNUPGHOME): only git's
# gpg.program (gpg-rt, pinned to /run/docker-ubuntu/gnupg) can find the key.
lf=""
c="$(dr -d --network none "${RTMNT[@]}" "${IDENT[@]}" -v "$work/secret.key:/run/host-gpg/secret.key:ro" "$img_id" sleep 600)" || true
if [ -n "$c" ] && wait_ready "$c"; then
  o="$(docker exec "$c" bash -c 'cd /tmp && git init -q g && cd g && git commit -q --allow-empty -m t </dev/null; echo "SIG=$(git log -1 --format=%G? 2>/dev/null)"
    echo "PROG=$(git config --get gpg.program)"; echo "GH=${GNUPGHOME:-unset}"' 2>&1)" || true
  grep -qxE 'SIG=[GU]' <<< "$o" || lf="$lf gpg-exec-not-signed:[$(grep -m1 '^SIG=' <<< "$o" || true)]"
  want "PROG=/home/$dev_user/scripts/gpg-rt" gpg-exec-program
  want "GH=unset" gpg-exec-has-gnupghome
else
  lf="$lf gpg-exec-container-not-ready:[$(docker logs "${c:-none}" 2>&1 | tail -n1 || true)]"
fi
legv gpg-exec-sign "$lf"

# (a2) SIGN_COMMITS=1 with a real identity: setup prints the throwaway key's
# fingerprint, and a commit made through `docker exec` is SSH-signed (G) by exactly
# that key. (check-public-image.sh keeps the bare no-flag run unsigned.)
# (f) then `docker restart` and a second run of setup in the same container: each
# re-runs cleanly with a NEW key (never reused) that signs.
lf=""
c="$(dr -d --network none "${RTMNT[@]}" "${IDENT[@]}" -e SIGN_COMMITS=1 "$img_id" sleep 600)" || true
sshsign() {   # sshsign CID WANT-FP TOKEN-PREFIX
  o="$(docker exec "$1" bash -c 'cd /tmp && rm -rf s && git init -q s && cd s && git commit -q --allow-empty -m t </dev/null; git log -1 --format="SIG=%G? KEY=%GK"' 2>&1)" || true
  grep -qxF "SIG=G KEY=$2" <<< "$o" || lf="$lf $3-not-signed:[$(grep -m1 '^SIG=' <<< "$o" || true)]"
}
fps() { sed -n 's/.*throwaway SSH key (\(SHA256:[^)]*\)).*/\1/p'; }
if [ -n "$c" ] && wait_ready "$c"; then
  fp="$(docker logs "$c" 2>&1 | fps | tail -n1)"
  if [ -z "$fp" ]; then
    lf="$lf sign-commits-no-key-printed:[$(docker logs "$c" 2>&1 | tail -n1 || true)]"
  else
    sshsign "$c" "$fp" sign-commits
    # second run in the SAME container (tmpfs keeps the old key): must make a new one
    o="$(docker exec "$c" "/home/$dev_user/scripts/setup-credentials.sh" 2>&1)" || true
    fp2="$(fps <<< "$o" | tail -n1)"
    if [ -z "$fp2" ]; then lf="$lf rerun-no-key-printed:[$(tail -n1 <<< "$o")]"
    elif [ "$fp2" = "$fp" ]; then lf="$lf rerun-key-reused:[$fp2]"
    else sshsign "$c" "$fp2" rerun; fi
    if docker restart -t 1 "$c" >/dev/null 2>&1 && wait_ready "$c"; then
      fp3="$(docker logs "$c" 2>&1 | fps | tail -n1)"
      n="$(docker logs "$c" 2>&1 | fps | wc -l)"
      if [ "$n" -ne 2 ] || [ -z "$fp3" ]; then lf="$lf restart-setup-did-not-rerun:[keys-printed=$n]"
      elif [ "$fp3" = "$fp" ] || [ "$fp3" = "$fp2" ]; then lf="$lf restart-key-reused:[$fp3]"
      else sshsign "$c" "$fp3" restart; fi
      bad="$(docker logs "$c" 2>&1 | grep -E 'reported a problem|is not mounted|not owned|symlink' || true)"
      [ -z "$bad" ] || lf="$lf restart-setup-complained:[${bad:0:80}]"
    else
      lf="$lf restart-not-ready"
    fi
  fi
else
  lf="$lf sign-commits-no-key-printed:[container-not-ready]"
fi
legv ssh-exec-sign-rerun-restart "$lf"

# (b) bare run WITHOUT the tmpfs, every secret input offered: identity only, in
# ~/.gitconfig.d/identity; no /run/docker-ubuntu, nothing of ours under /dev/shm,
# no key, PAT helper, GPG key, password or signing; the one-line --tmpfs hint.
lf=""
o="$(dr --rm --network none -w /tmp "${IDENT[@]}" -e SIGN_COMMITS=1 -e GITHUB_USER=smoke \
  -v "$work/secret.key:/run/host-gpg/secret.key:ro" -v "$work/pat:/run/secrets/github_pat:ro" \
  -v "$work/pw:/run/secrets/user_password:ro" "$img_id" bash -c '
  echo "EMAIL=$(git config --get user.email)|$(git config --show-origin --get user.email | cut -f1)"
  echo "RT=$(if [ -e /run/docker-ubuntu ]; then echo present; else echo absent; fi)"
  echo "SHM=$(find /dev/shm -user "$(id -u)" 2>/dev/null | wc -l)"
  echo "SIGN=$(git config --get commit.gpgsign || echo unset)"
  echo "CRED=$(git config --get-regexp "^credential" | wc -l)"
  echo "KEYS=$(find ~/.ssh /run -name "id_*" -user "$(id -u)" 2>/dev/null | wc -l)"
  echo "GPGSEC=$(gpg --batch --list-secret-keys 2>/dev/null | grep -c "^sec")"
  echo "SHADOW=$(sudo -n grep "^$(id -un):" /etc/shadow | cut -d: -f2 | cut -c1)"' 2>&1)" || true
want "EMAIL=smoke@example.com|file:/home/$dev_user/.gitconfig.d/identity" bare-identity
want "RT=absent" bare-runtime-dir
want "SHM=0" bare-wrote-dev-shm
want "SIGN=unset" bare-signing
want "CRED=0" bare-pat-helper
want "KEYS=0" bare-ssh-key
want "GPGSEC=0" bare-gpg-key
want "SHADOW=!" bare-password-set
[ "$(grep -cF -- "$HINT" <<< "$o" || true)" = 1 ] || lf="$lf bare-no-tmpfs-hint"
legv bare-identity-only "$lf"

# (c) a tmpfs that is not ours: another uid's, and Docker's default (root, 1777).
# Both refused: nothing written into it, no runtime pointer, no signing; identity
# and the hint as in the bare run.
for spec in "foreign-uid:uid=4242,gid=4242,mode=0700" "default-1777:"; do
  lf=""; name="${spec%%:*}"; opts="${spec#*:}"
  o="$(dr --rm --network none -w /tmp --tmpfs "/run/docker-ubuntu${opts:+:$opts}" "${IDENT[@]}" -e SIGN_COMMITS=1 "$img_id" bash -c '
    echo "RTFILES=$(find /run/docker-ubuntu -mindepth 1 2>/dev/null | wc -l)"
    echo "PTR=$(if [ -e ~/.gitconfig.d/runtime ]; then echo present; else echo absent; fi)"
    echo "SIGN=$(git config --get commit.gpgsign || echo unset)"
    echo "EMAIL=$(git config --get user.email)"' 2>&1)" || true
  want "RTFILES=0" "tmpfs-$name-written"
  want "PTR=absent" "tmpfs-$name-pointer"
  want "SIGN=unset" "tmpfs-$name-signing"
  want "EMAIL=smoke@example.com" "tmpfs-$name-identity"
  [ "$(grep -cF -- "$HINT" <<< "$o" || true)" = 1 ] || lf="$lf tmpfs-$name-no-hint"
  legv "refuse-tmpfs-$name" "$lf"
done

# (g) /run/docker-ubuntu that passes every ownership/mode check but is NOT a tmpfs
# mountpoint: only the gate's mountpoint and FSTYPE arms refuse these, and both
# shapes would otherwise persist the keys (a volume outlives the container; a dir
# in a derived image's layer is captured by `docker commit`). Each leg first proves
# its own shape (OWN=uid:700, the mount/fstype it claims), then the refusal.
rtprobe='echo "OWN=$(stat -c %u:%a /run/docker-ubuntu)"
  echo "MP=$(if mountpoint -q /run/docker-ubuntu; then echo yes; else echo no; fi)"
  echo "FS=$(findmnt -n -o FSTYPE -M /run/docker-ubuntu || echo none)"
  echo "RTFILES=$(find /run/docker-ubuntu -mindepth 1 2>/dev/null | wc -l)"
  echo "PTR=$(if [ -e ~/.gitconfig.d/runtime ]; then echo present; else echo absent; fi)"'
#   (g1) a named local volume (the docker data-root fs), chowned to the user, 0700.
lf=""
vol="$(docker volume create --label "$smoke_label" 2>/dev/null)" || true
if [ -n "$vol" ] && dr --rm --network none -u 0 -v "$vol:/x" --entrypoint sh "$img_id" \
     -c "chown $dev_uid:$dev_gid /x && chmod 700 /x" >/dev/null 2>&1; then
  o="$(dr --rm --network none -w /tmp -v "$vol:/run/docker-ubuntu" "${IDENT[@]}" -e SIGN_COMMITS=1 "$img_id" bash -c "$rtprobe" 2>&1)" || true
  want "OWN=$dev_uid:700" rt-volume-shape
  want "MP=yes" rt-volume-not-a-mount
  if ! grep -qE '^FS=[a-z0-9]+$' <<< "$o" || grep -qE '^FS=(tmpfs|none)$' <<< "$o"; then
    lf="$lf rt-volume-fstype:[$(grep -m1 '^FS=' <<< "$o" || true)]"
  fi
  want "RTFILES=0" rt-volume-written
  want "PTR=absent" rt-volume-pointer
  [ "$(grep -cF -- "$HINT" <<< "$o" || true)" = 1 ] || lf="$lf rt-volume-no-hint"
else
  lf="$lf rt-volume-setup-failed"
fi
legv refuse-rt-volume "$lf"
#   (g2) a user-owned 0700 directory baked into a derived image's layer. FROM the
#   NAME the caller passed (BuildKit resolves `FROM sha256:<id>` as a docker.io repo
#   and fails); the derived image's parent is then checked to be the image under test.
lf=""
if printf 'FROM %s\nUSER root\nRUN mkdir -m 700 /run/docker-ubuntu && chown %s:%s /run/docker-ubuntu\nUSER %s\n' \
     "$img" "$dev_uid" "$dev_gid" "$dev_user" \
     | docker build -q --network none -t "$derived_tag" - >/dev/null 2>&1 \
   && [ "$(docker image inspect -f '{{.Id}}' "$img" 2>/dev/null || true)" = "$img_id" ]; then
  o="$(dr --rm --network none -w /tmp "${IDENT[@]}" -e SIGN_COMMITS=1 "$derived_tag" bash -c "$rtprobe" 2>&1)" || true
  want "OWN=$dev_uid:700" rt-layer-shape
  want "MP=no" rt-layer-is-a-mount
  want "RTFILES=0" rt-layer-written
  want "PTR=absent" rt-layer-pointer
  [ "$(grep -cF -- "$HINT" <<< "$o" || true)" = 1 ] || lf="$lf rt-layer-no-hint"
else
  lf="$lf rt-layer-build-failed"
fi
legv refuse-rt-layer-dir "$lf"

# (h) a bare start with NO input at all prints nothing on stderr: the --tmpfs hint
# is only for a run that offered something the bare arm then dropped (leg (b)).
lf=""
rc=0
dr --rm --network none -w /tmp "$img_id" true >/dev/null 2>"$work/bare-stderr" || rc=$?
n="$(wc -c < "$work/bare-stderr")"
[ "$rc" -eq 0 ] || lf="$lf bare-noinput-rc:[$rc]"
[ "$n" -eq 0 ] || lf="$lf bare-noinput-stderr:[$n bytes: $(head -c 80 "$work/bare-stderr")]"
legv bare-noinput-silent "$lf"

# (w) make run-* WORKSPACE=DIR: the project bind-mounted at the SAME absolute path
# with -w there (the flags run-image adds), through the real entrypoint and the
# runtime tmpfs, offline. The project's .mise.toml pins a kind version the image
# lacks. Measured on the base image (mise 2026.12.7): that pin WINS inside the
# project without `mise trust`, and the kind shim fails "Missing tool version"
# (offline, MISE_NOT_FOUND_AUTO_INSTALL=false), while a tool the project does not
# pin (kubectl) still answers from the image. A file the container writes is owned
# on the host by the IMAGE uid (dev_uid), yours only when the image was built with
# your USER_UID (run-* warns otherwise); the dir is 0777 so the leg also runs where
# the host uid is not dev_uid (GitHub runners are uid 1001).
lf=""
wsd="$work/wsproj"
mkdir -p "$wsd" && chmod 0777 "$wsd" && printf '[tools]\nkind = "0.0.1"\n' > "$wsd/.mise.toml"
o="$(dr --rm -i --network none -e MISE_NOT_FOUND_AUTO_INSTALL=false "${RTMNT[@]}" "${IDENT[@]}" \
  --mount "type=bind,src=$wsd,dst=$wsd" -w "$wsd" "$img_id" bash -s 2>&1 <<'EOS'
echo "PWD=$PWD"
k="$(kind version 2>&1)"; echo "KIND_RC=$?"
case "$k" in *"Missing tool version"*) echo KIND_MISSING=1 ;; esac
kubectl version --client >/dev/null 2>&1 && echo KUBECTL=ok
touch ws-written && echo TOUCH=ok
EOS
)" || true
want "PWD=$wsd" ws-pwd
want KIND_MISSING=1 ws-project-pin-not-applied
grep -qx 'KIND_RC=[1-9][0-9]*' <<< "$o" || lf="$lf ws-project-pin-rc:[$(grep -m1 '^KIND_RC=' <<< "$o" || true)]"
want KUBECTL=ok ws-image-tool
want TOUCH=ok ws-write
wo="$(stat -c %u "$wsd/ws-written" 2>/dev/null || true)"
[ "$wo" = "$dev_uid" ] || lf="$lf ws-owner:[$wo, want $dev_uid]"
legv workspace-same-path "$lf"

# (d) shared IPC namespace (--ipc=container:, like --ipc=host). Same-uid peer: the
# configured victim leaves nothing of its own in the shared /dev/shm. Other-uid peer
# plants /dev/shm/docker-ubuntu/gitconfig (core.fsmonitor runs a command): the
# configured victim's git must never read it, and ssh must not look there for keys.
lf=""
v="$(dr -d --network none --ipc=shareable "${RTMNT[@]}" "${IDENT[@]}" -e SIGN_COMMITS=1 "$img_id" sleep 600)" || true
if [ -n "$v" ] && wait_ready "$v"; then
  o="$(dr --rm --network none --ipc=container:"$v" -u "$dev_uid" --entrypoint bash "$img_id" -c \
    'echo "PEERSHM=$(find /dev/shm -user "$(id -u)" 2>/dev/null | wc -l)"' 2>&1)" || true
  want "PEERSHM=0" peer-same-uid-sees-victim-files
  o="$(docker exec "$v" bash -c 'echo "SIGN=$(git config --get commit.gpgsign || echo unset)"' 2>&1)" || true
  want "SIGN=true" peer-same-uid-victim-not-configured
else
  lf="$lf peer-same-uid-not-ready"
fi
att="$(dr -d --network none --ipc=shareable -u 4242 --entrypoint sleep "$img_id" 600)" || true
if [ -n "$att" ] && docker exec -u 4242 "$att" sh -c 'mkdir -p /dev/shm/docker-ubuntu/ssh \
     && printf "[core]\n\tfsmonitor = touch /tmp/PLANTED\n" > /dev/shm/docker-ubuntu/gitconfig \
     && : > /dev/shm/docker-ubuntu/ssh/id_ed25519 && chmod -R a+rwx /dev/shm/docker-ubuntu' >/dev/null 2>&1; then
  o="$(dr --rm --network none --ipc=container:"$att" "${RTMNT[@]}" "${IDENT[@]}" -e SIGN_COMMITS=1 -w /tmp "$img_id" bash -c \
    'git init -q r && cd r && git status >/dev/null 2>&1; echo "FSMON=$(if [ -e /tmp/PLANTED ]; then echo fired; else echo none; fi)"
     echo "SHMN=$(find /dev/shm -user "$(id -u)" 2>/dev/null | wc -l)"
     echo "SIGN=$(git config --get commit.gpgsign || echo unset)"
     echo "SSHID=$(ssh -G github.com 2>/dev/null | grep -ci "^identityfile /dev/shm")"' 2>/dev/null)" || true
  grep -qx 'FSMON=none' <<< "$o" || lf="$lf shared-shm-config-read:[$(grep -m1 '^FSMON=' <<< "$o" || true)]"
  want "SHMN=0" peer-other-uid-victim-wrote-shm
  want "SIGN=true" peer-other-uid-victim-not-configured
  want "SSHID=0" shm-ssh-identityfile
else
  lf="$lf shared-shm-setup-failed"
fi
legv ipc-peers "$lf"

# (e) a home shared through --volumes-from (~/.gitconfig.d on a volume), read by a
# container that skips the entrypoint: the pointer the configured container left
# names only /run/docker-ubuntu (absent there), so a gitconfig planted in /dev/shm
# never runs.
lf=""
vol="$(docker volume create --label "$smoke_label" 2>/dev/null)" || true
if [ -n "$vol" ] && dr --rm --network none -u 0 -v "$vol:/x" --entrypoint chown "$img_id" "$dev_uid:$dev_gid" /x >/dev/null 2>&1; then
  a="$(dr -d --network none "${RTMNT[@]}" "${IDENT[@]}" -e SIGN_COMMITS=1 -v "$vol:/home/$dev_user/.gitconfig.d" "$img_id" sleep 600)" || true
  if [ -n "$a" ] && wait_ready "$a"; then
    o="$(dr --rm --network none --volumes-from "$a" -w /tmp --entrypoint bash "$img_id" -c \
      'mkdir -p /dev/shm/docker-ubuntu && printf "[core]\n\tfsmonitor = touch /tmp/PLANTED\n" > /dev/shm/docker-ubuntu/gitconfig
       echo "PTR=$(grep -c "path = /run/docker-ubuntu/gitconfig" ~/.gitconfig.d/runtime 2>/dev/null)"
       git init -q r && cd r && git status >/dev/null 2>&1; echo "FSMON=$(if [ -e /tmp/PLANTED ]; then echo fired; else echo none; fi)"' 2>/dev/null)" || true
    want "PTR=1" volumes-from-no-pointer
    want "FSMON=none" volumes-from-config-read
  else
    lf="$lf volumes-from-not-ready"
  fi
else
  lf="$lf volumes-from-setup-failed"
fi
legv volumes-from-home "$lf"

# --- Containers inside the dev container (make run-* opt-ins), offline. Same flags
# as the run-image recipe in the Makefile (keep the two in step).
# The nested engines must RUN a container, not just answer `info`: each nested leg
# feeds scripts/smoke-nested-in-image.sh (bash -s MODE; -i is load-bearing) into the
# dev container, which runs the image's static yq as a container (docker: a FROM
# scratch image built by the nested dockerd; podman: --rootfs) and prints KEY=value
# verdicts on stdout. Timings are printed for the record.
nested_in="$(dirname "$0")/smoke-nested-in-image.sh"
# (n1) DOCKER_NESTED=1: --privileged --init and /var/lib/docker on an anonymous volume
# (--rm removes it and everything the nested dockerd stored); entry.sh starts
# dockerd. stdout must be exactly the verdicts (nothing else may write there), stderr
# carries the success line. DOCKERD_WAIT_SECONDS=08 (bash would read it as bad octal)
# must be reported and replaced by the default, not kill start-dockerd.sh. Needs
# --privileged on the host running the smoke (GitHub's hosted runners allow it).
lf=""; t0=$SECONDS
o="$(dr --rm -i --network none --privileged --init -v /var/lib/docker -e DOCKER_NESTED=1 -e DOCKERD_WAIT_SECONDS=08 \
  "${RTMNT[@]}" "$img_id" bash -s docker < "$nested_in" 2>"$work/dn-stderr")" || true
t_dn=$((SECONDS - t0))
[ "$o" = "$(printf 'YQ=static\nDINFO=ok\nBUILD=ok\nRUN=ok')" ] \
  || lf="$lf docker-nested:[$(tr '\n' ' ' <<< "${o:0:160}")|$(tail -n 3 "$work/dn-stderr" | tr '\n' ' ' | head -c 200)]"
grep -q '^docker-nested: dockerd is running inside this container' "$work/dn-stderr" || lf="$lf docker-nested-no-success-line"
grep -q '^docker-nested: DOCKERD_WAIT_SECONDS 08 is not 0-9999' "$work/dn-stderr" || lf="$lf docker-nested-no-wait-fallback-line"
legv docker-nested "$lf"
# (n2) DOCKER_NESTED=1 WITHOUT --privileged: dockerd cannot start and exits; the wait
# stops as soon as it is gone (not after DOCKERD_WAIT_SECONDS, default 20), the
# failure is reported on stderr without the cgroup-preparation noise (the cgroup fs
# is read-only here), and the user's command still runs.
lf=""; t0=$SECONDS
o="$(dr --rm --network none -e DOCKER_NESTED=1 "${RTMNT[@]}" "$img_id" \
  bash -c 'echo CMD=ran' 2>"$work/dn2-stderr")" || true
t_dn2=$((SECONDS - t0))
[ "$o" = "CMD=ran" ] || lf="$lf docker-nested-unprivileged-cmd:[${o:0:80}]"
grep -q '^docker-nested: dockerd exited before it was ready' "$work/dn2-stderr" \
  || lf="$lf docker-nested-unprivileged-no-exit-line:[$(grep -m1 '^docker-nested:' "$work/dn2-stderr" || true)]"
# The noise has the shape of the root shell's own errors (measured with the group's
# 2>/dev/null removed: `start-dockerd: line N: /sys/fs/cgroup/...: Read-only file
# system` and a pathless `mkdir: Read-only file system`), never a dockerd log line
# (those start `time=` or `failed to start`), so an unpinned dockerd mentioning
# cgroup in the appended log tail cannot turn this red.
if grep -Eq '^(start-dockerd: line [0-9]+: |(mkdir|xargs|sed|sleep|setsid): )' "$work/dn2-stderr"; then
  lf="$lf docker-nested-unprivileged-cgroup-noise:[$(grep -Em1 '^(start-dockerd: line [0-9]+: |(mkdir|xargs|sed|sleep|setsid): )' "$work/dn2-stderr" | head -c 120)]"
fi
legv docker-nested-unprivileged "$lf"
# (n2b) DOCKERD_WAIT_SECONDS=0: no wait, so no failure report and no log tail, only
# the "starting in the background" line (unprivileged, so dockerd then dies unseen).
lf=""
o="$(dr --rm --network none -e DOCKER_NESTED=1 -e DOCKERD_WAIT_SECONDS=0 "${RTMNT[@]}" "$img_id" \
  bash -c 'echo CMD=ran' 2>"$work/dn3-stderr")" || true
[ "$o" = "CMD=ran" ] || lf="$lf docker-nested-nowait-cmd:[${o:0:80}]"
grep -qx 'docker-nested: not waiting (DOCKERD_WAIT_SECONDS=0); dockerd starting in the background (log: /var/log/dockerd-nested.log)' "$work/dn3-stderr" \
  || lf="$lf docker-nested-nowait-no-line:[$(grep -m1 '^docker-nested:' "$work/dn3-stderr" || true)]"
if grep -Eq '^docker-nested: dockerd (exited|did not)|^entry\.sh: DOCKER_NESTED=1 but' "$work/dn3-stderr"; then
  lf="$lf docker-nested-nowait-failure-reported"
fi
legv docker-nested-nowait "$lf"
# (n3) PODMAN_NESTED=1: the four relaxations, /dev/net/tun and an anonymous volume at
# ~/.local/share/containers (owned by the user because base pre-creates the dir):
# overlay storage, slirp4netns from the shipped containers.conf (passt is not
# installed), a working user namespace, and a container that runs.
lf=""; t0=$SECONDS
o="$(dr --rm -i --network none --cap-add SYS_ADMIN --security-opt apparmor=unconfined --security-opt seccomp=unconfined \
  --security-opt systempaths=unconfined --device /dev/net/tun -v "/home/$dev_user/.local/share/containers" "${RTMNT[@]}" "$img_id" \
  bash -s podman < "$nested_in" 2>"$work/pn-stderr")" || true
t_pn=$((SECONDS - t0))
want "YQ=static" podman-nested-yq
want "GD=overlay" podman-nested-graphdriver
want "NET=slirp4netns" podman-nested-network
want "UNSHARE=ok" podman-nested-unshare
want "OWN=$dev_user" podman-nested-storage-owner
want "RUN=ok" podman-nested-run
[ -z "$lf" ] || lf="$lf podman-nested-stderr:[$(tail -n 2 "$work/pn-stderr" | tr '\n' ' ' | head -c 200)]"
legv podman-nested "$lf"
echo "smoke: nested leg timings: docker-nested=${t_dn}s docker-nested-unprivileged=${t_dn2}s podman-nested=${t_pn}s"
fi
# gpg works where the entrypoint never runs (-u 0, --entrypoint, as `docker exec`,
# CI `container:` steps and k8s `command:` do): no image ENV may point it at a
# directory only the entrypoint creates.
o="$(dr --rm --network none -u 0 "$img_id" gpg --batch --list-keys 2>&1 >/dev/null; echo "RC=$?")" || true
grep -qx 'RC=0' <<< "$o" || sh_fail="$sh_fail gpg-as-root:[$(head -1 <<< "$o")]"
o="$(dr --rm --network none --entrypoint gpg "$img_id" --batch --list-keys 2>&1 >/dev/null; echo "RC=$?")" || true
grep -qx 'RC=0' <<< "$o" || sh_fail="$sh_fail gpg-no-entrypoint:[$(head -1 <<< "$o")]"
for u in 0 4242; do
  o="$(dr --rm --network none -u "$u" -w /tmp "$img_id" sh -c 'echo "UID=$(id -u)"' 2>/dev/null)" || true
  [ "$o" = "UID=$u" ] || sh_fail="$sh_fail entrypoint-as-uid-$u:[${o:0:80}]"
done
# Per-language settings that must reach `docker run IMG cmd` (image ENV layer).
case " $tools " in *" go "*)
  o="$(dr --rm --network none -w /tmp "$img_id" bash -c 'echo "$(go env GOTOOLCHAIN)|$(go env GOBIN)|$(go env GOFLAGS)|$HOME"' 2>/dev/null)" || true
  h="${o##*|}"
  [ -n "$h" ] && [ "$o" = "local|$h/go/bin||$h" ] || sh_fail="$sh_fail go-env:[$o]"
  # A go.work workspace must build (GOFLAGS=-mod=mod would break it).
  o="$(dr --rm --network none -w /tmp "$img_id" bash -c 'set -e; mkdir -p w/m && cd w/m && go mod init example.com/m >/dev/null 2>&1
    printf "package main\nfunc main() {}\n" > main.go && cd .. && go work init ./m && go build -o /dev/null ./m && echo WS=ok' 2>&1)" || true
  grep -qx 'WS=ok' <<< "$o" || sh_fail="$sh_fail go-workspace:[$(tail -1 <<< "$o")]"
  o="$(dr --rm --network none -w /tmp --entrypoint bash "$img_id" -ic 'echo "GR=$GOROOT"' 2>/dev/null)" || true
  grep -q '^GR=/' <<< "$o" || sh_fail="$sh_fail go-interactive-GOROOT";;
esac
case " $tools " in *" java "*)
  o="$(dr --rm --network none -w /tmp --entrypoint bash "$img_id" -c 'grep -c "^org.gradle.caching=true" ~/.gradle/gradle.properties' 2>/dev/null)" || true
  [ "$o" = "1" ] || sh_fail="$sh_fail java-gradle-properties";;
esac
case " $tools " in *" dotnet "*)
  o="$(dr --rm --network none -w /tmp --entrypoint bash "$img_id" -ic 'complete -p dotnet >/dev/null 2>&1 && echo C=1; case ":$PATH:" in *":$HOME/.dotnet/tools:"*) echo P=1;; esac' 2>/dev/null)" || true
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
