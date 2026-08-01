#!/usr/bin/env bash
# tests/run-integration.sh - Docker integration test suite

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "=========================================="
echo " Running buzz_deploy Docker Integration Suite "
echo "=========================================="

if ! command -v docker >/dev/null 2>&1; then
  echo "[SKIP] Docker executable not found on host." >&2
  echo "Docker integration tests require Docker Engine (>= 24.0) and Docker Compose plugin (>= 2.24.4)." >&2
  echo "Static tests passed, but Docker integration gates cannot run on this host." >&2
  exit 3
fi

export BUZZ_TEST_MODE=1
export RUN_ARM64_TEST=1

FAILED_TESTS=()

for test_script in "${SCRIPT_DIR}"/tests/integration/*_test.sh; do
  if [[ -f "${test_script}" ]]; then
    test_name="$(basename "${test_script}" .sh)"
    echo "--> Executing ${test_script}..."

    if ! bash "${test_script}"; then
      echo "FAIL: Integration script ${test_name} failed." >&2
      FAILED_TESTS+=("${test_name}")
    fi
  fi
done

# Post-suite safety assertion: inspect Compose project labels rather than
# resource names, so only resources owned by disposable projects are matched.
LEFTOVER_CONTAINERS="$(docker ps -a --format '{{.ID}} {{.Label "com.docker.compose.project"}}' | awk '$2 ~ /^buzz-(disp|ci)-/')"
LEFTOVER_VOLUMES="$(docker volume ls --format '{{.Name}} {{.Label "com.docker.compose.project"}}' | awk '$2 ~ /^buzz-(disp|ci)-/')"
LEFTOVER_NETWORKS="$(docker network ls --format '{{.ID}} {{.Label "com.docker.compose.project"}}' | awk '$2 ~ /^buzz-(disp|ci)-/')"

if [[ -n "${LEFTOVER_CONTAINERS}" || -n "${LEFTOVER_VOLUMES}" || -n "${LEFTOVER_NETWORKS}" ]]; then
  echo "FAIL: Post-suite residual test resources detected!" >&2
  [[ -n "${LEFTOVER_CONTAINERS}" ]] && echo "  Containers: ${LEFTOVER_CONTAINERS}" >&2
  [[ -n "${LEFTOVER_VOLUMES}" ]] && echo "  Volumes: ${LEFTOVER_VOLUMES}" >&2
  [[ -n "${LEFTOVER_NETWORKS}" ]] && echo "  Networks: ${LEFTOVER_NETWORKS}" >&2
  exit 4
fi

if [[ ${#FAILED_TESTS[@]} -gt 0 ]]; then
  echo "=========================================="
  echo " FAIL: Docker integration test failures: ${FAILED_TESTS[*]}" >&2
  echo "=========================================="
  exit 4
fi

echo "=========================================="
echo " PASS: Docker integration tests completed! "
echo "=========================================="
