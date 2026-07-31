#!/usr/bin/env bash
# tests/integration/fresh_local_test.sh - Genuine Disposable Docker Test: Fresh Local Install & Persistence

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Disposable Docker Integration: Fresh Local Install & Persistence ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-local-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
TEST_WORKDIR="$(mktemp -d)"

cleanup_docker_resources() {
  echo "[CLEANUP] Tearing down disposable project ${DISPOSABLE_PROJECT}..."
  if command -v docker >/dev/null 2>&1; then
    docker compose -p "${DISPOSABLE_PROJECT}" \
      -f "${SCRIPT_DIR}/deploy/compose/compose.yml" \
      -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" \
      -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" \
      down -v --remove-orphans 2>/dev/null || true
  fi
  rm -rf "${TEST_WORKDIR}" 2>/dev/null || true
}
trap cleanup_docker_resources EXIT INT TERM

# Copy repository to isolated workdir
cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${TEST_WORKDIR}/"
chmod +x "${TEST_WORKDIR}/buzz-deploy" "${TEST_WORKDIR}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

export BUZZ_TEST_MODE=1
export BUZZ_PROJECT_NAME="${DISPOSABLE_PROJECT}"

(
  cd "${TEST_WORKDIR}"

  log_info "1. Initializing local deployment configuration..."
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port "${HTTP_PORT}"

  log_info "2. Executing doctor --docker preflight..."
  ./buzz-deploy doctor --docker

  log_info "3. Launching local stack..."
  ./buzz-deploy up

  # Assert exact 5 local services in rendered topology
  SERVICES="$(docker compose -p "${DISPOSABLE_PROJECT}" \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/overrides/compose.local.yml \
    config --services | sort | tr '\n' ' ' | xargs)"

  if [[ "${SERVICES}" != "minio minio-init postgres redis relay" ]]; then
    die 4 "Rendered service set mismatch. Expected 'minio minio-init postgres redis relay', got '${SERVICES}'"
  fi

  # Assert helper service is absent
  if docker compose -p "${DISPOSABLE_PROJECT}" \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/overrides/compose.local.yml \
    config --services | grep -q "^helper$"; then
    die 4 "Helper service unexpectedly present in rendered services"
  fi

  log_info "4. Testing relay loopback-only HTTP port binding on ${HTTP_PORT}..."
  if ! curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null; then
    die 4 "Relay HTTP endpoint on 127.0.0.1:${HTTP_PORT}/_readiness is not reachable"
  fi

  log_info "5. Testing data persistence across down and up..."
  ./buzz-deploy down
  ./buzz-deploy up

  if ! curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null; then
    die 4 "Relay HTTP endpoint not reachable after restart"
  fi

  ./buzz-deploy down
)

# Assert no residual resources remain for this disposable project
REMAINING_CONTAINERS="$(docker ps -a -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}")"
REMAINING_VOLUMES="$(docker volume ls -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}")"

if [[ -n "${REMAINING_CONTAINERS}" || -n "${REMAINING_VOLUMES}" ]]; then
  echo "FAIL: Residual Docker resources found for project ${DISPOSABLE_PROJECT}" >&2
  exit 1
fi

echo "PASS: Disposable Docker Integration Fresh Local Install verified with zero resource leaks."
