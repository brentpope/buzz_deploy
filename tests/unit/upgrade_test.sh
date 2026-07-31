#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running upgrade module unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)

# 1. Upgrade plan without active lock must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy upgrade plan"

# 2. Record initial active lock (simulating first successful 'up')
setup_mock_docker
(
  cd "${FAKE_REPO}"
  ./buzz-deploy up
)

ACTIVE_LOCK="${FAKE_REPO}/.buzz-deploy/active-lock.json"
if [[ ! -f "${ACTIVE_LOCK}" ]]; then
  echo "FAIL: Active lock file missing after initial up" >&2
  exit 1
fi

# 3. Test upgrade plan output with active lock
out="$(cd "${FAKE_REPO}" && ./buzz-deploy upgrade plan)"
assert_contains "${out}" "Active upstream commit: c9aa55505c544c608ff71648bbfd21b235637f19" "Plan outputs active commit"
assert_contains "${out}" "Target upstream commit: c9aa55505c544c608ff71648bbfd21b235637f19" "Plan outputs target commit"

# 4. Test upgrade apply without --backup-dir fails with exit code 2
assert_status 2 bash -c "cd ${FAKE_REPO} && ./buzz-deploy upgrade apply"

# 5. Test upgrade apply with --backup-dir succeeds and updates active lock atomically
(
  cd "${FAKE_REPO}"
  ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}"
)

if [[ ! -f "${ACTIVE_LOCK}" ]]; then
  echo "FAIL: Active lock file missing after upgrade apply" >&2
  exit 1
fi

MODE="$(stat -c "%a" "${ACTIVE_LOCK}" 2>/dev/null || stat -f "%Lp" "${ACTIVE_LOCK}")"
assert_equals "600" "${MODE}" "Active lock file mode must be 0600"

teardown_test_env

echo "PASS: Upgrade module unit tests verified."
