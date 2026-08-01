#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ARM_TEST="${SCRIPT_DIR}/tests/integration/arm64_emulation_test.sh"
DAEMON_HELPER="${SCRIPT_DIR}/tests/integration/isolated_docker_daemon.sh"

echo "=== Running arm64 daemon isolation contract tests ==="

if rg -n 'docker[[:space:]]+image[[:space:]]+rm|subprocess\.run\(\["docker",[[:space:]]*"image",[[:space:]]*"rm"' "${ARM_TEST}"; then
  echo "FAIL: arm64 gate contains shared-daemon image removal" >&2
  exit 1
fi

if [[ ! -f "${DAEMON_HELPER}" ]]; then
  echo "FAIL: arm64 gate has no isolated Docker daemon helper" >&2
  exit 1
fi
if ! rg -q 'start_isolated_docker_daemon' "${ARM_TEST}"; then
  echo "FAIL: arm64 gate does not start the isolated Docker daemon" >&2
  exit 1
fi
if ! rg -q 'assert_shared_docker_images_unchanged' "${ARM_TEST}"; then
  echo "FAIL: arm64 gate does not prove shared image cache non-mutation" >&2
  exit 1
fi
if ! rg -q 'kill -INT "\$\{ISOLATED_DOCKERD_LAUNCHER_PID\}"' "${DAEMON_HELPER}"; then
  echo "FAIL: isolated-daemon cleanup cannot stop an early launcher without a pidfile" >&2
  exit 1
fi

echo "PASS: arm64 validation is isolated from shared Docker image state."
