#!/usr/bin/env bash
# tests/integration/backup_restore_test.sh - Docker Integration Test: Quiesced Backup & Destructive Restore

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Backup & Destructive Restore ==="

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
  ./buzz-deploy up
  ./buzz-deploy backup create --output "${OUT_DIR}"

  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"
  ./buzz-deploy backup verify "${ARCHIVE}"

  # Execute guarded destructive restore
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project "${BUZZ_PROJECT_NAME:-buzz-prod}"
  ./buzz-deploy status
  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Backup & Restore verified."
