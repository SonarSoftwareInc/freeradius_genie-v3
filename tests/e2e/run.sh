#!/usr/bin/env bash
# Usage: tests/e2e/run.sh <ubuntu version, e.g. 24.04>
# Boots a clean Ubuntu container with systemd, installs genie's dependencies the way the
# Knowledge Base tells customers to, then runs tests/e2e/scenario.sh inside it as root.
set -euo pipefail

version="${1:?usage: $0 <ubuntu version, e.g. 24.04>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
image="genie-e2e:${version}"
name="genie-e2e-${version//./}-$$"

# The official image's policy-rc.d stops packages from starting their services, which a real server does.
docker build --quiet -t "$image" --build-arg UBUNTU="$version" - <<'EOF'
ARG UBUNTU
FROM ubuntu:${UBUNTU}
ENV container=docker
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd systemd-sysv expect iproute2 \
 && rm -f /usr/sbin/policy-rc.d \
 && echo 'Throwaway genie e2e container: tests/e2e/scenario.sh may run here.' > /etc/genie-e2e-container \
 && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
EOF

cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT

docker run -d --name "$name" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock "$image" >/dev/null

state=''
for _ in $(seq 60); do
    state="$(docker exec "$name" systemctl is-system-running --wait 2>/dev/null || true)"
    [[ -n "$state" ]] && break
    sleep 1
done
case "$state" in
    running|degraded) ;;
    *) echo "systemd did not start in the container (state: $state)" >&2; exit 1 ;;
esac

docker exec "$name" mkdir -p /root/freeradius_genie-v3
tar -C "$root" --exclude=./.git --exclude=./.env --exclude=./.idea -cf - . \
    | docker exec -i "$name" tar -C /root/freeradius_genie-v3 -xf -

docker exec "$name" bash /root/freeradius_genie-v3/tests/e2e/scenario.sh
