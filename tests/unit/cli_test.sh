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

# 5. Production CLI routing must ignore all legacy test/project/root variables.
setup_test_env
setup_mock_docker
FAKE_REPO="${TEST_TMPDIR}/repo"
VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)
: > "${TEST_TMPDIR}/bin/mutations"
(
  cd "${FAKE_REPO}"
  BUZZ_TEST_MODE=1 BUZZ_PROJECT_NAME=buzz-disp-hostile ./buzz-deploy up
)
ROUTING_ARGS="$(cat "${TEST_TMPDIR}/bin/mutations")"
assert_contains "${ROUTING_ARGS}" "-p buzz-prod" "Production CLI must retain fixed project identity"
assert_not_contains "${ROUTING_ARGS}" "buzz-disp-hostile" "Ambient test project redirected production CLI"

assert_status 0 env REPO_ROOT=/tmp/buzz-hostile-root STATE_DIR=/tmp/buzz-hostile-state \
  BUZZ_TEST_MODE=1 BUZZ_PROJECT_NAME=buzz-disp-hostile \
  "${FAKE_REPO}/buzz-deploy" version
teardown_test_env

# 6. Non-interactive init without any owner source must exit with status 2
setup_test_env
assert_status 2 bash -c "cd ${TEST_TMPDIR}/repo && REPO_ROOT=${TEST_TMPDIR}/repo ./buzz-deploy init --non-interactive --mode local"
teardown_test_env

# 7. Non-interactive init with both owner sources must exit with status 2
setup_test_env
assert_status 2 bash -c "cd ${TEST_TMPDIR}/repo && REPO_ROOT=${TEST_TMPDIR}/repo ./buzz-deploy init --non-interactive --mode local --owner-pubkey 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef --generate-owner-key"
teardown_test_env

echo "PASS: CLI dispatcher unit tests verified."
