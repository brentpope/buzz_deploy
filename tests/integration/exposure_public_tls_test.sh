#!/usr/bin/env bash
# tests/integration/exposure_public_tls_test.sh - Disposable Docker Integration Test: Public TLS & Transition to Local

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"
source "${SCRIPT_DIR}/tests/integration/test_launcher.sh"

echo "=== Running Disposable Docker Integration: Public TLS & Transition to Local ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-pub-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
CADDY_HTTP=$(( 30000 + RANDOM % 5000 ))
CADDY_HTTPS=$(( 35000 + RANDOM % 5000 ))
TEST_WORKDIR="$(mktemp -d)"
NATIVE_PLATFORM="$(get_docker_platform)"
CLEANUP_COMPLETE=0

cleanup_docker_resources() {
  local original_status=$?
  local cleanup_status=0
  trap - EXIT INT TERM
  if [[ ${CLEANUP_COMPLETE} -eq 0 ]]; then
    cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}" || cleanup_status=1
    rm -rf "${TEST_WORKDIR}" || cleanup_status=1
  fi
  if [[ ${original_status} -ne 0 ]]; then
    exit "${original_status}"
  fi
  exit "${cleanup_status}"
}
trap cleanup_docker_resources EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

create_test_installation "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}"

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${TEST_WORKDIR}"

  log_info "1. Initializing public-tls configuration for buzz.localhost..."
  ./buzz-deploy init --non-interactive \
    --mode public-tls \
    --domain buzz.localhost \
    --accept-public-exposure \
    --owner-pubkey "${VALID_PUBKEY}" \
    --http-port "${HTTP_PORT}" \
    --caddy-http-port "${CADDY_HTTP}" \
    --caddy-https-port "${CADDY_HTTPS}"

  log_info "2. Launching public-tls stack..."
  ./buzz-deploy up

  # Assert 6 services in rendered public topology
  SERVICES="$(docker compose -p "${DISPOSABLE_PROJECT}" \
    --env-file deploy/compose/.env \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/compose/compose.caddy.yml \
    -f deploy/overrides/compose.caddy.images.yml \
    config --services | sort | tr '\n' ' ' | xargs)"

  if [[ "${SERVICES}" != "caddy minio minio-init postgres redis relay" ]]; then
    die 4 "Public topology mismatch. Expected 'caddy minio minio-init postgres redis relay', got '${SERVICES}'"
  fi

  # Helper must be absent
  if docker compose -p "${DISPOSABLE_PROJECT}" \
    --env-file deploy/compose/.env \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/compose/compose.caddy.yml \
    -f deploy/overrides/compose.caddy.images.yml \
    config --services | grep -q "^helper$"; then
    die 4 "Helper service unexpectedly present in public topology"
  fi

  log_info "3. Testing HTTP routing through Caddy on port ${CADDY_HTTP}..."
  for _ in {1..15}; do
    if curl --noproxy '*' -sf -H "Host: buzz.localhost" "http://127.0.0.1:${CADDY_HTTP}/_readiness" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  if ! curl --noproxy '*' -sf -H "Host: buzz.localhost" "http://127.0.0.1:${CADDY_HTTP}/_readiness" >/dev/null; then
    die 4 "Caddy proxy to relay on http://127.0.0.1:${CADDY_HTTP}/_readiness failed"
  fi

  log_info "4. Reconfiguring stack to local mode..."
  ./buzz-deploy reconfigure --non-interactive --mode local --http-port "${HTTP_PORT}" --confirm-local-transition

  # Derive committed local port from .env
  COMMITTED_HTTP_PORT="$(grep '^BUZZ_HTTP_PORT=' deploy/compose/.env | cut -d= -f2)"
  if [[ -z "${COMMITTED_HTTP_PORT}" ]]; then
    die 4 "BUZZ_HTTP_PORT missing from committed .env after reconfigure"
  fi

  if [[ "${COMMITTED_HTTP_PORT}" != "${HTTP_PORT}" ]]; then
    die 4 "Committed BUZZ_HTTP_PORT (${COMMITTED_HTTP_PORT}) does not match requested port (${HTTP_PORT})"
  fi

  # Assert Caddy container is removed
  if docker ps -a \
    --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" \
    --filter "label=com.docker.compose.service=caddy" \
    --format '{{.ID}}' | grep -q .; then
    die 4 "Caddy container still exists after transition to local mode"
  fi

  # Assert rendered local topology binds loopback-only on committed port
  RENDERED_TOPOLOGY="$(docker compose -p "${DISPOSABLE_PROJECT}" \
    --env-file deploy/compose/.env \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/overrides/compose.local.yml \
    config --format json)"
  python3 -c '
import json
import sys

expected_port = int(sys.argv[1])
config = json.load(sys.stdin)
ports = config["services"]["relay"].get("ports", [])
expected = [p for p in ports if p.get("target") == 3000]
if len(expected) != 1:
    raise SystemExit(f"Expected exactly one rendered relay port targeting 3000, got {ports!r}")
port = expected[0]
if port.get("host_ip") != "127.0.0.1" or int(port.get("published", 0)) != expected_port:
    raise SystemExit(f"Rendered local relay port is not 127.0.0.1:{expected_port}:3000: {port!r}")
' "${COMMITTED_HTTP_PORT}" <<< "${RENDERED_TOPOLOGY}"

  # Assert relay is bound loopback-only and readiness succeeds on committed port
  for _ in {1..15}; do
    if curl -sf "http://127.0.0.1:${COMMITTED_HTTP_PORT}/_readiness" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  if ! curl -sf "http://127.0.0.1:${COMMITTED_HTTP_PORT}/_readiness" >/dev/null; then
    die 4 "Relay HTTP endpoint on 127.0.0.1:${COMMITTED_HTTP_PORT}/_readiness not reachable after transition to local mode"
  fi

  ./buzz-deploy down
)

cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}"
rm -rf "${TEST_WORKDIR}"
CLEANUP_COMPLETE=1

echo "PASS: Disposable Docker Integration Public TLS & Transition to Local verified."
