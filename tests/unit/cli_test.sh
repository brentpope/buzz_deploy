#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running CLI dispatcher unit tests ==="

# 1. Test --help output and exit code 0
out="$("${SCRIPT_DIR}/buzz-deploy" --help)"
assert_contains "${out}" "buzz-deploy v" "Help output contains version header"
assert_contains "${out}" "Usage:" "Help output contains usage"

# 2. Test version command and exit code 0
out="$("${SCRIPT_DIR}/buzz-deploy" version)"
assert_contains "${out}" "buzz-deploy v1.0.0" "Version output matches expected"

# 3. Test unknown command exits with 2
assert_status 2 "${SCRIPT_DIR}/buzz-deploy" unknown-command

# 4. Test no args exits with 2
assert_status 2 "${SCRIPT_DIR}/buzz-deploy"

echo "PASS: CLI dispatcher unit tests verified."
