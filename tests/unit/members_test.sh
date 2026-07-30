#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/members.sh"

echo "=== Running members module unit tests ==="

setup_test_env

# 1. Test pubkey format validation
VALID_HEX="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
VALID_NPUB="npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq"
INVALID_PK="short_invalid_pubkey"
INVALID_NPUB="npub1INVALIDBECH32_CHARACTERS!!!"

if ! is_valid_pubkey_format "${VALID_HEX}"; then
  echo "FAIL: 64-hex pubkey must be valid" >&2
  exit 1
fi

if ! is_valid_pubkey_format "${VALID_NPUB}"; then
  echo "FAIL: npub bech32 pubkey must be valid" >&2
  exit 1
fi

if is_valid_pubkey_format "${INVALID_PK}"; then
  echo "FAIL: short invalid pubkey must be rejected" >&2
  exit 1
fi

if is_valid_pubkey_format "${INVALID_NPUB}"; then
  echo "FAIL: invalid npub character set must be rejected" >&2
  exit 1
fi

# 2. Test invalid action exit code 2
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/members.sh && run_members invalid_action"

# 3. Test invalid role exit code 2
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/members.sh && run_members_add ${VALID_HEX} --role superadmin"

# 4. Test same-second collision guard
guard_same_second_collision
ts1="$(cat "${STATE_DIR}/last_member_op_timestamp")"
guard_same_second_collision
ts2="$(cat "${STATE_DIR}/last_member_op_timestamp")"
if [[ "${ts1}" -eq "${ts2}" ]]; then
  echo "FAIL: guard_same_second_collision did not advance timestamp" >&2
  exit 1
fi

teardown_test_env

echo "PASS: Members module unit tests verified."
