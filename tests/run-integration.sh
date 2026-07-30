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

# Set unique test project name seam for CI / disposable isolation
export BUZZ_PROJECT_NAME="buzz-ci-${GITHUB_RUN_ID:-local}-${RANDOM}"
export BUZZ_TEST_MODE=1

echo "Using disposable integration project: ${BUZZ_PROJECT_NAME}"

# Cleanup trap for disposable test project passing full compose file flags
cleanup_ci_project() {
  echo "Cleaning up integration project ${BUZZ_PROJECT_NAME}..."
  docker compose -p "${BUZZ_PROJECT_NAME}" \
    -f "${SCRIPT_DIR}/deploy/compose/compose.yml" \
    -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" \
    -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" \
    down -v --remove-orphans 2>/dev/null || true
}
trap cleanup_ci_project EXIT

# Integration test execution
for test_script in "${SCRIPT_DIR}"/tests/integration/*_test.sh; do
  if [[ -f "${test_script}" ]]; then
    echo "--> Executing ${test_script}..."
    bash "${test_script}"
  fi
done

echo "=========================================="
echo " PASS: Docker integration tests completed! "
echo "=========================================="
