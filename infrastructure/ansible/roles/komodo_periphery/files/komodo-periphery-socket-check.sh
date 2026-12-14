#!/bin/sh
set -eu

# Only act if Docker daemon is reachable and komodo-periphery container is running
docker info >/dev/null 2>&1 || exit 0
[ "$(docker inspect -f '{{.State.Running}}' komodo-periphery 2>/dev/null || true)" = "true" ] || exit 0

# Detect stale /var/run/docker.sock bind-mount caused by dockerd restart under live-restore
if ! docker exec komodo-periphery docker version >/dev/null 2>&1; then
  logger -t komodo-periphery-socket-check "Stale Docker socket inside komodo-periphery detected; restarting container." 2>/dev/null || true
  docker restart komodo-periphery >/dev/null
  echo "RESTARTED"
fi
