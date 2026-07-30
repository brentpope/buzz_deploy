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

# Execute each standard integration test with isolated project name and clean volumes
for test_script in "${SCRIPT_DIR}"/tests/integration/*_test.sh; do
  if [[ -f "${test_script}" ]]; then
    test_name="$(basename "${test_script}" .sh)"

    # Skip arm64 emulation gate in standard amd64 integration loop unless explicitly requested
    if [[ "${test_name}" == "arm64_emulation_test" && "${RUN_ARM64_TEST:-0}" != "1" ]]; then
      echo "--> Skipping ${test_name} (runs in dedicated arm64 CI job with QEMU)"
      continue
    fi

    export BUZZ_PROJECT_NAME="buzz-ci-${test_name}-${GITHUB_RUN_ID:-local}-${RANDOM}"
    echo "--> Executing ${test_script} (project: ${BUZZ_PROJECT_NAME})..."

    # Pre-clean any leftover volumes for this project
    docker compose -p "${BUZZ_PROJECT_NAME}" \
      -f "${SCRIPT_DIR}/deploy/compose/compose.yml" \
      -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" \
      -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" \
      down -v --remove-orphans 2>/dev/null || true

    (
      bash "${test_script}"
    )

    # Post-clean containers and volumes for exact test isolation
    docker compose -p "${BUZZ_PROJECT_NAME}" \
      -f "${SCRIPT_DIR}/deploy/compose/compose.yml" \
      -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" \
      -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" \
      down -v --remove-orphans 2>/dev/null || true
  fi
done

echo "=========================================="
echo " PASS: Docker integration tests completed! "
echo "=========================================="
