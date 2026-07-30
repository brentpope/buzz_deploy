#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running upgrade module unit tests ==="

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

# 2. Test upgrade plan
out="$(cd "${FAKE_REPO}" && ./buzz-deploy upgrade plan)"
assert_contains "${out}" "Current repository target commit: c9aa55505c544c608ff71648bbfd21b235637f19" "Plan outputs target commit"

# 3. Test upgrade apply without --backup-dir fails with exit code 2
assert_status 2 bash -c "cd ${FAKE_REPO} && ./buzz-deploy upgrade apply"

# 4. Test upgrade apply with --backup-dir succeeds and creates active lock
(
  cd "${FAKE_REPO}"
  ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}"
)

ACTIVE_LOCK="${FAKE_REPO}/.buzz-deploy/active-lock.json"
if [[ ! -f "${ACTIVE_LOCK}" ]]; then
  echo "FAIL: Active lock file missing after upgrade apply" >&2
  exit 1
fi

MODE="$(stat -c "%a" "${ACTIVE_LOCK}" 2>/dev/null || stat -f "%Lp" "${ACTIVE_LOCK}")"
assert_equals "600" "${MODE}" "Active lock file mode must be 0600"

teardown_test_env

echo "PASS: Upgrade module unit tests verified."
