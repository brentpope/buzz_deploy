#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running doctor unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)

# 1. Doctor static check should pass
(
  cd "${FAKE_REPO}"
  ./buzz-deploy doctor --static
)

# 2. Doctor static check fails if lock file is missing or tampered
echo "{}" > "${FAKE_REPO}/deploy/upstream.lock.json"

set +e
(
  cd "${FAKE_REPO}"
  ./buzz-deploy doctor --static 2>/dev/null
)
DOC_RES=$?
set -e

if [[ ${DOC_RES} -eq 0 ]]; then
  echo "FAIL: doctor --static should fail when lock file is tampered" >&2
  exit 1
fi

teardown_test_env

echo "PASS: Doctor unit tests passed."
