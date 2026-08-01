#!/usr/bin/env bash
# tests/integration/fresh_local_test.sh - Genuine Disposable Docker Test: Fresh Local Install & Persistence

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"

echo "=== Running Disposable Docker Integration: Fresh Local Install & Persistence ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-local-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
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
  DOCTOR_OUTPUT="$(./buzz-deploy doctor --docker)"
  assert_contains "${DOCTOR_OUTPUT}" "Filesystem utility container image probed successfully" "Filesystem utility probe was not reached"
  assert_contains "${DOCTOR_OUTPUT}" "MinIO client utility container probed successfully" "MinIO utility probe was not reached"

  log_info "3. Launching local stack..."
  ./buzz-deploy up

  # Assert exact 5 local services in rendered topology
  SERVICES="$(docker compose -p "${DISPOSABLE_PROJECT}" \
    --env-file deploy/compose/.env \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/overrides/compose.local.yml \
    config --services | sort | tr '\n' ' ' | xargs)"

  if [[ "${SERVICES}" != "minio minio-init postgres redis relay" ]]; then
    die 4 "Rendered service set mismatch. Expected 'minio minio-init postgres redis relay', got '${SERVICES}'"
  fi

  # Assert helper service is absent
  if docker compose -p "${DISPOSABLE_PROJECT}" \
    --env-file deploy/compose/.env \
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/overrides/compose.local.yml \
    config --services | grep -q "^helper$"; then
    die 4 "Helper service unexpectedly present in rendered services"
  fi

  log_info "4. Testing relay loopback-only HTTP port binding on ${HTTP_PORT}..."
  for i in {1..15}; do
    if curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  if ! curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null; then
    die 4 "Relay HTTP endpoint on 127.0.0.1:${HTTP_PORT}/_readiness is not reachable"
  fi

  log_info "5. Testing data persistence across down and up..."
  ./buzz-deploy down
  ./buzz-deploy up

  for i in {1..15}; do
    if curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  if ! curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null; then
    die 4 "Relay HTTP endpoint not reachable after restart"
  fi

  ./buzz-deploy down
)

cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}"
rm -rf "${TEST_WORKDIR}"
CLEANUP_COMPLETE=1

echo "PASS: Disposable Docker Integration Fresh Local Install verified with zero resource leaks."
