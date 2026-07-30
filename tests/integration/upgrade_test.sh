#!/usr/bin/env bash
# tests/integration/upgrade_test.sh - Docker Integration Test: Upgrade Plan, Apply, and Recovery

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Upgrade Plan & Apply ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"
cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port 3000

  # Active lock missing before first up
  assert_status 4 ./buzz-deploy upgrade plan

  ./buzz-deploy up
  ./buzz-deploy upgrade plan
  ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}"

  ACTIVE_LOCK=".buzz-deploy/active-lock.json"
  if [[ ! -f "${ACTIVE_LOCK}" ]]; then
    echo "FAIL: Active lock missing after upgrade apply" >&2
    exit 1
  fi

  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Upgrade Plan & Apply verified."
