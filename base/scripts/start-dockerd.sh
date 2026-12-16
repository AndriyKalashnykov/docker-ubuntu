#!/bin/bash
#
# DOCKER_NESTED=1 (make run-* adds it with --privileged --init and an anonymous
# volume at /var/lib/docker): start a Docker daemon INSIDE this container.
# Called by entry.sh as a child process, as the image user (passwordless sudo).
# Every message goes to stderr: stdout belongs to the user's command.
#
# Without --privileged dockerd cannot start (no mounts, no cgroup writes, no
# iptables): it exits, the wait stops at once and the failure is reported with the
# tail of its log, never fatal to the container. DOCKERD_WAIT_SECONDS (0-9999, no
# leading zero; default 20) bounds the wait for the socket; any other value is
# reported and the default used (bash would read 08 as bad octal and die). 0 means
# do not wait: one line says dockerd is starting in the background, exit 0.
set -euo pipefail

log=/var/log/dockerd-nested.log
sock=/var/run/docker.sock
wait_s="${DOCKERD_WAIT_SECONDS:-20}"
if ! [[ "$wait_s" =~ ^(0|[1-9][0-9]{0,3})$ ]]; then
    printf 'docker-nested: DOCKERD_WAIT_SECONDS %q is not 0-9999 (no leading zero); using 20\n' "$wait_s" >&2
    wait_s=20
fi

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
# where it is not needed; the whole block is silenced as a group, because a failing
# `>` redirection reports before a trailing 2>/dev/null applies (unprivileged, the
# cgroup fs is read-only: ~20 noise lines). Then dockerd in its own session,
# detached from this shell; the root shell prints its PID (setsid does not fork: a
# background child of a non-interactive shell is not a process-group leader).
# shellcheck disable=SC2016  # the body is run by the root shell, with $1 = the log
pid="$(sudo -n bash -c '
    {
        if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
            mkdir -p /sys/fs/cgroup/init
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs || :
                if sed -e "s/ / +/g" -e "s/^/+/" < /sys/fs/cgroup/cgroup.controllers \
                     > /sys/fs/cgroup/cgroup.subtree_control; then
                    break
                fi
                sleep 0.1
            done
        fi
    } 2>/dev/null
    setsid dockerd > "$1" 2>&1 < /dev/null &
    echo "$!"
' start-dockerd "$log")" || pid=""
if ! [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
    echo "docker-nested: could not start dockerd (sudo failed)" >&2
    exit 1
fi

# alive: the dockerd process exists and is not a zombie (without --init nothing may
# reap it). /proc/<pid>/stat is world-readable; field 3 follows the ") " of comm.
alive() {
    local st
    st="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 1
    st="${st##*) }"
    [ "${st%% *}" != Z ]
}

if [ "$wait_s" = 0 ]; then
    echo "docker-nested: not waiting (DOCKERD_WAIT_SECONDS=0); dockerd starting in the background (log: $log)" >&2
    exit 0
fi

reason="did not come up within ${wait_s}s"
deadline=$((SECONDS + wait_s))
while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -S "$sock" ] && timeout 3 docker info >/dev/null 2>&1; then
        echo "docker-nested: dockerd is running inside this container (log: $log)" >&2
        exit 0
    fi
    if ! alive; then
        reason="exited before it was ready"
        break
    fi
    sleep 0.25
done
echo "docker-nested: dockerd $reason (did run-* add --privileged?); last lines of $log:" >&2
tail -n 20 "$log" >&2 2>/dev/null || sudo -n tail -n 20 "$log" >&2 || true
exit 1
