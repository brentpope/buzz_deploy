#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running lifecycle unit tests ==="

setup_test_env
setup_mock_docker

FAKE_REPO="${TEST_TMPDIR}/repo"
VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)

MUTATION_LOG="${TEST_TMPDIR}/bin/mutations"
MEMBER_KEY="abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd"

assert_all_mutators_refused() {
  local label="$1"
  : > "${MUTATION_LOG}"
  assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy restart"
  assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy migrate"
  assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy members add ${MEMBER_KEY}"
  assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy members remove ${MEMBER_KEY}"
  if [[ -s "${MUTATION_LOG}" ]]; then
    echo "FAIL: ${label} guard allowed Docker mutation:" >&2
    sed 's/^/  /' "${MUTATION_LOG}" >&2
    exit 1
  fi
}

# 1. Verify initial active-lock does not exist before first up
if [[ -f "${STATE_DIR}/active-lock.json" ]]; then
  echo "FAIL: active-lock.json should not exist prior to first successful up" >&2
  exit 1
fi
assert_all_mutators_refused "missing active lock"

# An unavailable Docker inventory is not evidence that first start is safe.
touch "${TEST_TMPDIR}/bin/fail-resource-query"
: > "${MUTATION_LOG}"
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy up"
if [[ -s "${MUTATION_LOG}" || -f "${STATE_DIR}/active-lock.json" ]]; then
  echo "FAIL: First up mutated state after Docker resource inventory failed." >&2
  exit 1
fi
rm -f "${TEST_TMPDIR}/bin/fail-resource-query"

# 2. Run up and verify active-lock.json is created after success
(
  cd "${FAKE_REPO}"
  ./buzz-deploy up
)

if [[ ! -f "${STATE_DIR}/active-lock.json" ]]; then
  echo "FAIL: active-lock.json must be recorded after successful up" >&2
  exit 1
fi

# 3. Test active-lock divergence refusal on every mutator
# Tamper with active-lock
echo '{"schema": 2, "upstream": {"commit": "0000000000000000000000000000000000000000"}}' > "${STATE_DIR}/active-lock.json"

set +e
(
  cd "${FAKE_REPO}"
  ./buzz-deploy up 2>/dev/null
)
DIV_RES=$?
set -e

if [[ ${DIV_RES} -ne 4 ]]; then
  echo "FAIL: Divergent active-lock on 'up' should exit with status 4, got ${DIV_RES}" >&2
  exit 1
fi
assert_all_mutators_refused "divergent/corrupt active lock"

# 4. A valid matching active lock is still unstable while any operation journal
# is incomplete.
cp "${FAKE_REPO}/deploy/upstream.lock.json" "${STATE_DIR}/active-lock.json"
chmod 0600 "${STATE_DIR}/active-lock.json"
echo '{"phase":"MUTATION"}' > "${STATE_DIR}/restore-in-progress.json"
chmod 0600 "${STATE_DIR}/restore-in-progress.json"
assert_all_mutators_refused "incomplete restore journal"
rm -f "${STATE_DIR}/restore-in-progress.json"

echo '{"phase":"PRE_UPGRADE"}' > "${STATE_DIR}/upgrade-in-progress.json"
chmod 0600 "${STATE_DIR}/upgrade-in-progress.json"
assert_all_mutators_refused "incomplete upgrade journal"
rm -f "${STATE_DIR}/upgrade-in-progress.json"

# 5. Healthy state reaches each guarded command.
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restart
  ./buzz-deploy migrate
  ./buzz-deploy members add "${MEMBER_KEY}"
  ./buzz-deploy members remove "${MEMBER_KEY}"
)

teardown_test_env

echo "PASS: Lifecycle unit tests passed."
