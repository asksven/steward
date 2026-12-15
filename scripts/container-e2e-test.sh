#!/usr/bin/env bash
# Container E2E test for steward.
#
# Boots the REAL image entrypoint in BOTH uid modes (root and non-root, as used
# on the fleet), against a REAL bare control repo served over HTTP, and
# verifies the full lifecycle:
#   1. entrypoint reaches steady state (crond is PID 1, container stays up)
#   2. the crontab is actually installed
#   3. startup logs have no crond/crontab errors
#   4. a cron-triggered reconcile ACTUALLY runs (boot reconcile + a second one
#      after the minute boundary) with the full container environment
#
# This catches busybox-vs-cronie regressions (missing binaries, rejected
# flags, crontab backup path, environment not inherited by cron jobs) that
# unit tests cannot see (they bypass the entrypoint) and binary-presence
# checks miss (they never run cron).
set -euo pipefail

IMAGE="${1:-asksven/steward:smoke}"
PORT="${E2E_PORT:-18080}"
WORK=$(mktemp -d)
HTTP_PID=""

cleanup() {
  for c in steward-e2e-root steward-e2e-nonroot; do
    docker rm -f "$c" >/dev/null 2>&1 || true
  done
  if [ -n "$HTTP_PID" ]; then kill "$HTTP_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# Real bare control repo served over dumb HTTP (plain HTTP is accepted by
# validate_repo_url); the node has no manifests, so reconcile succeeds
# without touching Docker Compose.
mkdir -p "$WORK/src/nodes/testnode"
git -C "$WORK/src" init -q -b main
git -C "$WORK/src" config user.email test@example.com
git -C "$WORK/src" config user.name test
touch "$WORK/src/nodes/testnode/.gitkeep"
git -C "$WORK/src" add -A
git -C "$WORK/src" commit -qm init
git clone -q --bare "$WORK/src" "$WORK/control.git"
git -C "$WORK/control.git" update-server-info
python3 -m http.server "$PORT" --directory "$WORK" --bind 0.0.0.0 >/dev/null 2>&1 &
HTTP_PID=$!
sleep 1
# 127.0.0.1 inside the container is the container itself; reach the runner's
# HTTP server through the Docker host gateway.
CONTROL_URL="http://host.docker.internal:${PORT}/control.git"

run_case() {
  local mode="$1"; shift
  local name="steward-e2e-${mode}"
  local state pid1 starts done_n ok=0

  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" "$@" \
    --add-host=host.docker.internal:host-gateway \
    -e CONTROL_REPO_URL="$CONTROL_URL" \
    -e GITOPS_NODE_NAME=testnode \
    -e GITOPS_ROOT=/tmp/git \
    "$IMAGE" >/dev/null

  # 1) crond must become PID 1 and the container must stay running
  pid1=""
  for _ in $(seq 1 40); do
    state=$(docker inspect -f '{{.State.Status}}' "$name")
    if [ "$state" != running ]; then
      echo "FAIL($mode): container exited during startup ($state)" >&2
      docker logs "$name" 2>&1 | tail -50
      return 1
    fi
    pid1=$(docker exec "$name" sh -c 'tr -d "\0" < /proc/1/comm' 2>/dev/null || true)
    if [ "$pid1" = crond ]; then break; fi
    sleep 1
  done
  if [ "$pid1" != crond ]; then
    echo "FAIL($mode): PID 1 is not crond (got ${pid1:-unknown})" >&2
    return 1
  fi

  # 2) crontab installed
  if ! docker exec "$name" crontab -l | grep -q 'steward.py reconcile'; then
    echo "FAIL($mode): crontab not installed" >&2
    return 1
  fi

  # 3) no crond/crontab errors in startup logs
  if docker logs "$name" 2>&1 | grep -qiE 'crontab: not found|invalid option|No such file or directory'; then
    echo "FAIL($mode): startup error in logs" >&2
    docker logs "$name" 2>&1 | tail -50
    return 1
  fi

  # 4) wait for a cron-triggered reconcile (boot + at least one cron tick)
  for _ in $(seq 1 100); do
    state=$(docker inspect -f '{{.State.Status}}' "$name")
    if [ "$state" != running ]; then
      echo "FAIL($mode): container exited while waiting for cron tick ($state)" >&2
      docker logs "$name" 2>&1 | tail -50
      return 1
    fi
    starts=$(docker logs "$name" 2>&1 | grep -c 'Starting reconciliation' || true)
    done_n=$(docker logs "$name" 2>&1 | grep -c 'No apps to reconcile' || true)
    if [ "$starts" -ge 2 ] && [ "$done_n" -ge 2 ]; then ok=1; break; fi
    sleep 2
  done
  if [ "$ok" != 1 ]; then
    echo "FAIL($mode): no cron-triggered reconcile within timeout" >&2
    docker logs "$name" 2>&1 | tail -50
    return 1
  fi

  # 5) the cron reconcile must have run with the full container env
  if docker logs "$name" 2>&1 | grep -q 'CONTROL_REPO_URL is not set'; then
    echo "FAIL($mode): cron reconcile ran without container env" >&2
    docker logs "$name" 2>&1 | tail -50
    return 1
  fi

  echo "PASS($mode): startup + cron-triggered reconcile OK"
}

run_case root -e STEWARD_UID=0
run_case nonroot -e STEWARD_UID=1000 -e STEWARD_GID=1000 -v /var/run/docker.sock:/var/run/docker.sock
