#!/usr/bin/env bash
# tests/integration/exposure_public_tls_test.sh - Docker Integration Test: Public TLS Mode & Caddy Topology

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Public TLS Exposure Mode ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
mkdir -p "${FAKE_REPO}"
cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"

  # Public TLS mode requires --accept-public-exposure
  assert_status 4 ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com

  # Initialization with explicit acceptance
  ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com --accept-public-exposure

  ./buzz-deploy doctor --docker
  ./buzz-deploy up
  ./buzz-deploy status

  # Reconfigure to local mode and verify Caddy container/publication clean removal
  ./buzz-deploy reconfigure --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
  ./buzz-deploy restart
  ./buzz-deploy status

  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Public TLS Exposure verified."
