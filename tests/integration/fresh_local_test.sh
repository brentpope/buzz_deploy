#!/usr/bin/env bash
# tests/integration/fresh_local_test.sh - Docker Integration Test: Fresh Local Install & Auth/Membership Enforcement

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Fresh Local Install & Fail-Closed Policies ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
mkdir -p "${FAKE_REPO}"
cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port 3000
  ./buzz-deploy doctor --docker
  ./buzz-deploy up
  ./buzz-deploy status

  # Verify closed-relay policy in generated .env
  grep -q "BUZZ_REQUIRE_AUTH_TOKEN=true" deploy/compose/.env
  grep -q "BUZZ_REQUIRE_RELAY_MEMBERSHIP=true" deploy/compose/.env

  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Fresh Local Install verified."
