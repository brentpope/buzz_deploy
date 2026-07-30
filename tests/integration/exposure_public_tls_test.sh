#!/usr/bin/env bash
# tests/integration/exposure_public_tls_test.sh - Docker Integration Test: Public TLS Mode, Caddy Topology & Clean Removal

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Public TLS Exposure Mode & Caddy Route Removal ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
mkdir -p "${FAKE_REPO}"
cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"

  # 1. Public TLS mode requires --accept-public-exposure
  assert_status 4 ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com

  # 2. Initialization with explicit acceptance
  ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com --caddy-http-port 8088 --caddy-https-port 8443 --accept-public-exposure

  ./buzz-deploy doctor --docker
  ./buzz-deploy up
  ./buzz-deploy status

  # Probe public route (Caddy HTTP port 8088)
  echo "Probing public HTTP route on Caddy port 8088..."
  local res
  res="$(curl -sI -o /dev/null -w "%{http_code}" http://127.0.0.1:8088/ || echo "000")"
  if [[ "${res}" == "000" ]]; then
    echo "FAIL: Public route on Caddy port 8088 is unreachable" >&2
    exit 1
  fi
  echo "Public route responded with HTTP code ${res} (Caddy active)."

  # 3. Reconfigure to local mode and verify Caddy container & route clean removal
  echo "Reconfiguring to local mode..."
  ./buzz-deploy reconfigure --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port 3000
  ./buzz-deploy restart
  ./buzz-deploy status

  # Verify Caddy service is completely absent from running services
  if docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" ps --services | grep -q "^caddy$"; then
    echo "FAIL: Caddy container still running after reconfiguring to local mode" >&2
    exit 1
  fi

  # Verify Caddy HTTP port 8088 is no longer listening / liberated
  local res_after
  res_after="$(curl -sI --max-time 2 -o /dev/null -w "%{http_code}" http://127.0.0.1:8088/ || echo "000")"
  if [[ "${res_after}" != "000" ]]; then
    echo "FAIL: Caddy port 8088 is still open after transition to local mode" >&2
    exit 1
  fi

  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Public TLS Exposure & Route Removal verified."
