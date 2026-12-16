#!/bin/bash
#
# DOCKER_NESTED=1 (make run-* adds it with --privileged --init and an anonymous
# volume at /var/lib/docker): start a Docker daemon INSIDE this container.
# Called by entry.sh as a child process, as the image user (passwordless sudo).
# Every message goes to stderr: stdout belongs to the user's command.
#
# Without --privileged dockerd cannot start (no mounts, no cgroup writes, no
# iptables); the failure is reported with the tail of its log, never fatal to the
# container. DOCKERD_WAIT_SECONDS (default 20) bounds the wait for the socket.
set -euo pipefail

log=/var/log/dockerd-nested.log
sock=/var/run/docker.sock
wait_s="${DOCKERD_WAIT_SECONDS:-20}"
[[ "$wait_s" =~ ^[0-9]+$ ]] || wait_s=20

if [ -S "$sock" ]; then
    echo "docker-nested: $sock already exists; not starting another dockerd" >&2
    exit 0
fi
if ! command -v dockerd >/dev/null 2>&1; then
    echo "docker-nested: dockerd is not installed in this image" >&2
    exit 1
fi
if ! sudo -n true 2>/dev/null; then
    echo "docker-nested: passwordless sudo is unavailable; dockerd not started" >&2
    exit 1
fi

# As root: the cgroup v2 preparation of moby's hack/dind (move every process out
# of the root cgroup into /init, then enable the controllers for children; writing
# subtree_control fails with EBUSY while the root cgroup has processes). Bounded
# retry: a process forked between the two steps makes the write fail once. Harmless
# where it is not needed. Then dockerd in its own session, detached from this shell.
# shellcheck disable=SC2016  # the body is run by the root shell, with $1 = the log
sudo -n bash -c '
    if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
        mkdir -p /sys/fs/cgroup/init
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || :
            if sed -e "s/ / +/g" -e "s/^/+/" < /sys/fs/cgroup/cgroup.controllers \
                 > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; then
                break
            fi
            sleep 0.1
        done
    fi
    setsid dockerd > "$1" 2>&1 < /dev/null &
' start-dockerd "$log" >&2

deadline=$((SECONDS + wait_s))
while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -S "$sock" ] && docker info >/dev/null 2>&1; then
        echo "docker-nested: dockerd is running inside this container (log: $log)" >&2
        exit 0
    fi
    sleep 0.25
done
echo "docker-nested: dockerd did not come up within ${wait_s}s (did run-* add --privileged?); last lines of $log:" >&2
tail -n 20 "$log" >&2 2>/dev/null || sudo -n tail -n 20 "$log" >&2 || true
exit 1
