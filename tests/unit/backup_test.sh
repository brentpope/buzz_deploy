#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running backup module unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"

cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

# 1. Initialize configuration in fake repo
(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)

# 2. Backup output path inside repo must be refused (exit code 4)
IN_REPO_OUT="${FAKE_REPO}/in_repo_backups"
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy backup create --output ${IN_REPO_OUT}"

# 3. Valid backup creation outside repo
(
  cd "${FAKE_REPO}"
  ./buzz-deploy backup create --output "${OUT_DIR}"
)

ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"
if [[ ! -f "${ARCHIVE}" ]]; then
  echo "FAIL: Expected backup archive file not found" >&2
  exit 1
fi

MODE="$(stat -c "%a" "${ARCHIVE}" 2>/dev/null || stat -f "%Lp" "${ARCHIVE}")"
assert_equals "600" "${MODE}" "Backup archive permissions must be 0600"

# 4. Verify backup archive
(
  cd "${FAKE_REPO}"
  ./buzz-deploy backup verify "${ARCHIVE}"
)

teardown_test_env

echo "PASS: Backup module unit tests verified."
