# Containers inside a dev container

Reference for the four `run-*` opt-ins. What each grants, and the warning to read first:
[README](../README.md#containers-inside-a-dev-container-docker-and-podman).

## Settings

| Variable | Default | Use |
|----------|---------|-----|
| `DOCKER_SOCKET_PATH` | the current `docker context`'s `unix://` socket | the host Docker socket `DOCKER_SOCKET=1` mounts |
| `PODMAN_SOCKET_PATH` | `$XDG_RUNTIME_DIR/podman/podman.sock` | the host podman socket `PODMAN_SOCKET=1` forwards |
| `DOCKERD_WAIT_SECONDS` | `20` | with `DOCKER_NESTED=1`: seconds to wait for the inner `dockerd`, `0`-`9999`; `0` does not wait: the first `docker` command may find no socket yet |

Set them in the shell or on the command line, never in `.env`. A `DOCKER_NESTED=1` daemon
logs to `/var/log/dockerd-nested.log`; its images and containers are deleted when the
container exits.

Allowed combinations include `DOCKER_SOCKET=1 PODMAN_SOCKET=1` (both host engines),
`DOCKER_NESTED=1 PODMAN_NESTED=1` (both inside) and `DOCKER_NESTED=1 PODMAN_SOCKET=1`.

## Troubleshooting

- **`no socket there` for `DOCKER_SOCKET_PATH`**: fix `DOCKER_SOCKET_PATH`, or check the
  current context with `docker context ls`.
- **`is not a local unix socket` or `cannot read the current docker context endpoint`**:
  run `docker context use default`; `run-*` needs a local daemon.
- **`no socket there` for `PODMAN_SOCKET_PATH`, or `XDG_RUNTIME_DIR is empty`**: run
  `systemctl --user enable --now podman.socket` from a login session, or set
  `PODMAN_SOCKET_PATH`.
- **`rootless or userns-remapped Docker engine is not supported yet`**: the socket opt-ins
  need a rootful Docker engine.
- **`docker info failed: the Docker daemon is not running, or docker is podman-docker`**:
  start Docker. A host whose `docker` is the podman-docker shim is not supported.
- **A socket path refused**: it must be absolute and may not contain `:`, `,`,
  whitespace or `* ? [`.
- **Socket gone after restarting the host daemon or `podman.socket`**: restart the
  container.
- **`has no DEV_NESTED_OPTINS=1`**: the image predates the nested opt-ins. Rebuild it
  (`make build-java`, …) or `docker pull` it as the error prints; if `run-*` has just
  pulled it, build it locally.
- **`DOCKER_NESTED=1` and `dockerd exited before it was ready` or `did not come up
  within Ns`**: read the printed tail of `/var/log/dockerd-nested.log`; raise the wait
  with `DOCKERD_WAIT_SECONDS=60`.
- **Docker Desktop for Linux**: `DOCKER_SOCKET=1` is untested there: its daemon
  runs in a VM, so the host socket path the recipe mounts may not be the daemon's.
- **`PODMAN_SOCKET=1` commands fail**: compare `podman --version` inside with
  `podman version` on the host; a different major version may be refused (untested).
