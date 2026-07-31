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

# 1. Verify initial active-lock does not exist before first up
if [[ -f "${STATE_DIR}/active-lock.json" ]]; then
  echo "FAIL: active-lock.json should not exist prior to first successful up" >&2
  exit 1
fi

# 2. Run up and verify active-lock.json is created after success
(
  cd "${FAKE_REPO}"
  ./buzz-deploy up
)

if [[ ! -f "${STATE_DIR}/active-lock.json" ]]; then
  echo "FAIL: active-lock.json must be recorded after successful up" >&2
  exit 1
fi

# 3. Test active-lock divergence refusal on up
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

teardown_test_env

echo "PASS: Lifecycle unit tests passed."
