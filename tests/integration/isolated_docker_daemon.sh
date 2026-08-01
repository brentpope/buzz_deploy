#!/usr/bin/env bash
# Throwaway Docker daemon lifecycle for architecture validation.

set -euo pipefail

ISOLATED_DOCKER_ROOT=""
ISOLATED_DOCKERD_LAUNCHER_PID=""
ISOLATED_DOCKERD_READY=0
SHARED_DOCKER_ENDPOINT=""
SHARED_IMAGE_SNAPSHOT=""
ORIGINAL_DOCKER_HOST_SET=0
ORIGINAL_DOCKER_HOST=""
ORIGINAL_DOCKER_CONTEXT_SET=0
ORIGINAL_DOCKER_CONTEXT=""

snapshot_docker_images() {
  local endpoint="$1"
  local destination="$2"
  docker -H "${endpoint}" image ls --no-trunc --format '{{.ID}}' | sort -u > "${destination}"
}

start_isolated_docker_daemon() {
  if ! command -v dockerd >/dev/null 2>&1 || ! command -v docker >/dev/null 2>&1; then
    echo "FAIL: Isolated arm64 validation requires docker and dockerd." >&2
    return 3
  fi
  if ! sudo -n true; then
    echo "FAIL: Isolated arm64 validation requires passwordless sudo for a dedicated daemon." >&2
    return 3
  fi
  if [[ ! -r /proc/sys/fs/binfmt_misc/qemu-aarch64 ]] || ! grep -Fxq enabled /proc/sys/fs/binfmt_misc/qemu-aarch64; then
    echo "FAIL: arm64 QEMU binfmt is not registered; runtime proof cannot be downgraded to manifest-only validation." >&2
    return 3
  fi

  SHARED_DOCKER_ENDPOINT="$(docker context inspect --format '{{.Endpoints.docker.Host}}')"
  SHARED_IMAGE_SNAPSHOT="$(mktemp /tmp/buzz-shared-image-snapshot.XXXXXX)"
  snapshot_docker_images "${SHARED_DOCKER_ENDPOINT}" "${SHARED_IMAGE_SNAPSHOT}"

  if [[ -v DOCKER_HOST ]]; then
    ORIGINAL_DOCKER_HOST_SET=1
    ORIGINAL_DOCKER_HOST="${DOCKER_HOST}"
  fi
  if [[ -v DOCKER_CONTEXT ]]; then
    ORIGINAL_DOCKER_CONTEXT_SET=1
    ORIGINAL_DOCKER_CONTEXT="${DOCKER_CONTEXT}"
  fi

  ISOLATED_DOCKER_ROOT="$(mktemp -d /tmp/buzz-isolated-dockerd.XXXXXX)"
  chmod 0700 "${ISOLATED_DOCKER_ROOT}"
  sudo -n dockerd \
    --host "unix://${ISOLATED_DOCKER_ROOT}/docker.sock" \
    --data-root "${ISOLATED_DOCKER_ROOT}/data" \
    --exec-root "${ISOLATED_DOCKER_ROOT}/exec" \
    --pidfile "${ISOLATED_DOCKER_ROOT}/docker.pid" \
    --group docker \
    --storage-driver vfs \
    --bridge none \
    --iptables=false \
    --ip6tables=false \
    --ip-forward=false \
    --ip-masq=false \
    --userland-proxy=false \
    > "${ISOLATED_DOCKER_ROOT}/dockerd.log" 2>&1 &
  ISOLATED_DOCKERD_LAUNCHER_PID=$!

  export DOCKER_HOST="unix://${ISOLATED_DOCKER_ROOT}/docker.sock"
  unset DOCKER_CONTEXT
  local attempt
  for attempt in $(seq 1 30); do
    if docker info >/dev/null 2>&1; then
      ISOLATED_DOCKERD_READY=1
      break
    fi
    if ! kill -0 "${ISOLATED_DOCKERD_LAUNCHER_PID}" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  if [[ ${ISOLATED_DOCKERD_READY} -ne 1 ]]; then
    echo "FAIL: Dedicated Docker daemon did not become ready." >&2
    sed -n '1,240p' "${ISOLATED_DOCKER_ROOT}/dockerd.log" >&2
    return 3
  fi

  local actual_root
  actual_root="$(docker info --format '{{.DockerRootDir}}')"
  if [[ "${actual_root}" != "${ISOLATED_DOCKER_ROOT}/data" ]]; then
    echo "FAIL: Docker client did not connect to the isolated data root." >&2
    return 4
  fi
  echo "[ISOLATION] Dedicated Docker daemon ready at ${DOCKER_HOST}."
}

assert_shared_docker_images_unchanged() {
  local after_snapshot
  after_snapshot="$(mktemp /tmp/buzz-shared-image-after.XXXXXX)"
  if ! snapshot_docker_images "${SHARED_DOCKER_ENDPOINT}" "${after_snapshot}"; then
    rm -f -- "${after_snapshot}"
    echo "FAIL: Could not query shared Docker image state after arm64 validation." >&2
    return 1
  fi
  if ! cmp -s "${SHARED_IMAGE_SNAPSHOT}" "${after_snapshot}"; then
    echo "FAIL: Shared Docker image IDs changed during isolated arm64 validation." >&2
    diff -u "${SHARED_IMAGE_SNAPSHOT}" "${after_snapshot}" >&2 || true
    rm -f -- "${after_snapshot}"
    return 1
  fi
  rm -f -- "${after_snapshot}"
  echo "[ISOLATION] Shared Docker image IDs are unchanged."
}

cleanup_isolated_docker_daemon() {
  local cleanup_status=0
  if [[ ${ISOLATED_DOCKERD_READY:-0} -eq 1 ]]; then
    local residual
    if ! residual="$(docker ps -a -q)"; then
      echo "FAIL: Could not query isolated daemon containers during cleanup." >&2
      cleanup_status=1
    elif [[ -n "${residual}" ]]; then
      echo "FAIL: Residual containers remained in the isolated daemon: ${residual//$'\n'/ }" >&2
      cleanup_status=1
    fi
  fi

  if [[ -n "${ISOLATED_DOCKER_ROOT:-}" && -f "${ISOLATED_DOCKER_ROOT}/docker.pid" ]]; then
    local daemon_pid
    daemon_pid="$(cat "${ISOLATED_DOCKER_ROOT}/docker.pid")"
    if ! sudo -n kill -INT "${daemon_pid}"; then
      echo "FAIL: Could not signal the isolated Docker daemon." >&2
      cleanup_status=1
    fi
    local attempt
    for attempt in $(seq 1 30); do
      if ! sudo -n kill -0 "${daemon_pid}" 2>/dev/null; then
        break
      fi
      sleep 1
    done
    if sudo -n kill -0 "${daemon_pid}" 2>/dev/null; then
      echo "FAIL: Isolated Docker daemon did not stop after SIGINT." >&2
      cleanup_status=1
      if ! sudo -n kill -KILL "${daemon_pid}"; then
        echo "FAIL: Could not terminate the isolated Docker daemon." >&2
        cleanup_status=1
      fi
    fi
  elif [[ -n "${ISOLATED_DOCKERD_LAUNCHER_PID:-}" ]] && \
       sudo -n kill -0 "${ISOLATED_DOCKERD_LAUNCHER_PID}" 2>/dev/null; then
    if ! sudo -n kill -INT "${ISOLATED_DOCKERD_LAUNCHER_PID}"; then
      echo "FAIL: Could not signal the early isolated Docker daemon launcher." >&2
      cleanup_status=1
    fi
    local launcher_attempt
    for launcher_attempt in $(seq 1 30); do
      if ! sudo -n kill -0 "${ISOLATED_DOCKERD_LAUNCHER_PID}" 2>/dev/null; then
        break
      fi
      sleep 1
    done
    if sudo -n kill -0 "${ISOLATED_DOCKERD_LAUNCHER_PID}" 2>/dev/null; then
      echo "FAIL: Early isolated Docker daemon launcher did not stop after SIGINT." >&2
      cleanup_status=1
      if ! sudo -n kill -KILL "${ISOLATED_DOCKERD_LAUNCHER_PID}"; then
        echo "FAIL: Could not terminate the early isolated Docker daemon launcher." >&2
        cleanup_status=1
      fi
    fi
  fi

  if [[ -n "${ISOLATED_DOCKERD_LAUNCHER_PID:-}" ]]; then
    if ! wait "${ISOLATED_DOCKERD_LAUNCHER_PID}"; then
      echo "FAIL: Isolated Docker daemon launcher exited uncleanly." >&2
      cleanup_status=1
    fi
  fi

  if [[ ${ORIGINAL_DOCKER_HOST_SET:-0} -eq 1 ]]; then
    export DOCKER_HOST="${ORIGINAL_DOCKER_HOST}"
  else
    unset DOCKER_HOST
  fi
  if [[ ${ORIGINAL_DOCKER_CONTEXT_SET:-0} -eq 1 ]]; then
    export DOCKER_CONTEXT="${ORIGINAL_DOCKER_CONTEXT}"
  else
    unset DOCKER_CONTEXT
  fi

  if [[ -n "${ISOLATED_DOCKER_ROOT:-}" && -e "${ISOLATED_DOCKER_ROOT}" ]]; then
    if ! sudo -n rm -rf -- "${ISOLATED_DOCKER_ROOT}"; then
      echo "FAIL: Could not remove the isolated Docker data root." >&2
      cleanup_status=1
    fi
  fi
  if [[ -n "${SHARED_IMAGE_SNAPSHOT:-}" && -e "${SHARED_IMAGE_SNAPSHOT}" ]]; then
    if ! rm -f -- "${SHARED_IMAGE_SNAPSHOT}"; then
      echo "FAIL: Could not remove the shared-image snapshot file." >&2
      cleanup_status=1
    fi
  fi
  ISOLATED_DOCKERD_READY=0
  return "${cleanup_status}"
}
