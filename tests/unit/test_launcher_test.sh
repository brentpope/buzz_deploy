#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/test_launcher.sh"

echo "=== Running isolated test launcher unit tests ==="

TEST_TMPDIR="$(mktemp -d)"
export TEST_TMPDIR
setup_mock_docker
TEST_COPY="${TEST_TMPDIR}/isolated-copy"
PROJECT="buzz-disp-launcher-unit"
VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

create_test_installation "${PROJECT}" "${TEST_COPY}"
(
  cd "${TEST_COPY}"
  BUZZ_TEST_MODE=1 BUZZ_PROJECT_NAME=buzz-prod \
    REPO_ROOT=/tmp/hostile-root STATE_DIR=/tmp/hostile-state \
    ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
  BUZZ_TEST_MODE=1 BUZZ_PROJECT_NAME=buzz-prod \
    REPO_ROOT=/tmp/hostile-root STATE_DIR=/tmp/hostile-state \
    ./buzz-deploy up
)

ROUTING_ARGS="$(cat "${TEST_TMPDIR}/bin/mutations")"
assert_contains "${ROUTING_ARGS}" "-p ${PROJECT}" "Test launcher did not use generated disposable identity"
assert_not_contains "${ROUTING_ARGS}" "-p buzz-prod" "Hostile ambient project influenced test launcher"
grep -Fxq "PROJECT_NAME=${PROJECT}" "${TEST_COPY}/.buzz-deploy/state.env"
test ! -e /tmp/hostile-state

rm -rf -- "${TEST_TMPDIR}"
echo "PASS: Isolated test launcher unit tests passed."
