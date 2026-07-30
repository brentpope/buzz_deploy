#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running restore module unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"

cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

# 1. Initialize and create valid backup
(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
  ./buzz-deploy backup create --output "${OUT_DIR}"
)

ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"

# 2. Restore without project confirmation must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy restore ${ARCHIVE}"

# 3. Restore with wrong project confirmation must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy restore ${ARCHIVE} --confirm-project wrong-project"

# 4. Restore with correct project confirmation succeeds
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project buzz-prod
)

teardown_test_env

echo "PASS: Restore module unit tests verified."
