#!/usr/bin/env bash
# Runs INSIDE a dev container that smoke-image.sh starts with a nested opt-in's
# flags (fed on stdin: `bash -s docker|podman`). Proves the nested engine really
# RUNS a container, offline: the image's own statically linked yq (a mise tool in
# base/.mise.toml, so in every image) is the whole container filesystem, and the
# container must print exactly what the outer yq prints for --version.
#   docker  dockerd (started by entry.sh): `docker info`, then a FROM scratch image
#           built from yq and run with `docker run` (BuildKit, no registry access).
#   podman  rootless podman: storage driver, network command and storage owner from
#           `podman info`, `podman unshare`, then `podman run --rootfs <dir>`.
# Prints KEY=value verdict lines on stdout; smoke-image.sh asserts each one. Kept
# out of smoke-image.sh on purpose: the container starts here happen INSIDE the dev
# container (removed with it by --rm), not on the host where check-smoke-dr.sh
# requires the labelled `dr` wrapper.
set -uo pipefail
mode="${1:-}"
bin="$(mise which yq 2>/dev/null || true)"
if [ -z "$bin" ] || [ ! -x "$bin" ]; then echo "YQ=missing"; exit 1; fi
# A dynamic executable cannot run FROM scratch. Static only on ldd's positive
# answer (rc 1 and "not a dynamic executable"): a missing or broken ldd (rc 127, …)
# is reported, never read as static.
lo="$(LC_ALL=C ldd "$bin" 2>&1)"; lrc=$?
if [ "$lrc" -eq 0 ]; then echo "YQ=dynamic"; exit 1; fi
if [ "$lrc" -ne 1 ] || ! grep -q 'not a dynamic executable' <<< "$lo"; then
  echo "YQ=ldd-unknown:rc=$lrc"; exit 1
fi
want="$("$bin" --version 2>/dev/null || true)"
if [ -z "$want" ]; then echo "YQ=no-version"; exit 1; fi
echo "YQ=static"
d="$(mktemp -d)"
cp "$bin" "$d/yq"
got=""
case "$mode" in
  docker)
    if docker info --format '{{.Driver}}' >/dev/null; then echo "DINFO=ok"; fi
    printf 'FROM scratch\nCOPY yq /yq\nENTRYPOINT ["/yq"]\n' > "$d/Dockerfile"
    if docker build -q -t smoke-nested "$d" >/dev/null; then echo "BUILD=ok"; fi
    got="$(docker run --rm smoke-nested --version)" || true
    ;;
  podman)
    podman info --format 'GD={{.Store.GraphDriverName}}{{println}}NET={{.Host.RootlessNetworkCmd}}' || true
    if podman unshare true; then echo "UNSHARE=ok"; fi
    echo "OWN=$(stat -c %U ~/.local/share/containers)"
    got="$(podman run --rm --rootfs "$d" /yq --version)" || true
    ;;
  *) echo "MODE=unknown:$mode"; exit 1 ;;
esac
if [ "$got" = "$want" ]; then echo "RUN=ok"; else echo "RUN=[${got:0:80}]"; fi
