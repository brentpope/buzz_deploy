#!/usr/bin/env bash
# tests/integration/exposure_public_tls_test.sh - Disposable Docker Integration Test: Public TLS & Transition to Local

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Disposable Docker Integration: Public TLS & Transition to Local ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-pub-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
CADDY_HTTP=$(( 30000 + RANDOM % 5000 ))
CADDY_HTTPS=$(( 35000 + RANDOM % 5000 ))
TEST_WORKDIR="$(mktemp -d)"

cleanup_docker_resources() {
  echo "[CLEANUP] Tearing down disposable project ${DISPOSABLE_PROJECT}..."
  if [[ "${DISPOSABLE_PROJECT}" == "buzz-prod" ]]; then
    echo "[ERROR] Refusing cleanup for protected project 'buzz-prod'" >&2
    return 1
  fi

  if command -v docker >/dev/null 2>&1; then
    local native_platform="linux/amd64"
    if [[ -f "${SCRIPT_DIR}/lib/buzz-deploy/common.sh" ]]; then
      # shellcheck source=lib/buzz-deploy/common.sh
      source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh" 2>/dev/null || true
      if command -v get_docker_platform >/dev/null 2>&1; then
        native_platform="$(get_docker_platform 2>/dev/null || echo "linux/amd64")"
      fi
    fi

    if [[ -d "${TEST_WORKDIR}" && -f "${TEST_WORKDIR}/deploy/compose/.env" ]]; then
      local mode
      mode="$(grep '^EXPOSURE_MODE=' "${TEST_WORKDIR}/deploy/compose/.env" | cut -d= -f2 || echo "public-tls")"
      local compose_flags=(
        "-p" "${DISPOSABLE_PROJECT}"
        "--env-file" "${TEST_WORKDIR}/deploy/compose/.env"
        "-f" "${TEST_WORKDIR}/deploy/compose/compose.yml"
        "-f" "${TEST_WORKDIR}/deploy/overrides/compose.images.yml"
      )
      if [[ "${mode}" == "public-tls" ]]; then
        compose_flags+=(
          "-f" "${TEST_WORKDIR}/deploy/compose/compose.caddy.yml"
          "-f" "${TEST_WORKDIR}/deploy/overrides/compose.caddy.images.yml"
        )
      else
        compose_flags+=(
          "-f" "${TEST_WORKDIR}/deploy/overrides/compose.local.yml"
        )
      fi

      DOCKER_DEFAULT_PLATFORM="${native_platform}" BUZZ_DOCKER_PLATFORM="${native_platform}" \
        docker compose "${compose_flags[@]}" down -v --remove-orphans || echo "[WARN] Compose down returned non-zero during cleanup" >&2
    fi

    local rem_c rem_v rem_n
    rem_c="$(docker ps -a -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" 2>/dev/null || true)"
    if [[ -n "${rem_c}" ]]; then
      echo "[CLEANUP] Removing residual containers for ${DISPOSABLE_PROJECT}: ${rem_c}" >&2
      docker rm -f ${rem_c} || true
    fi

    rem_v="$(docker volume ls -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" 2>/dev/null || true)"
    if [[ -n "${rem_v}" ]]; then
      echo "[CLEANUP] Removing residual volumes for ${DISPOSABLE_PROJECT}: ${rem_v}" >&2
      docker volume rm -f ${rem_v} || true
    fi

    rem_n="$(docker network ls -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" 2>/dev/null || true)"
    if [[ -n "${rem_n}" ]]; then
      echo "[CLEANUP] Removing residual networks for ${DISPOSABLE_PROJECT}: ${rem_n}" >&2
      docker network rm ${rem_n} || true
    fi
  fi
  rm -rf "${TEST_WORKDIR}" 2>/dev/null || true
}
trap cleanup_docker_resources EXIT INT TERM

cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${TEST_WORKDIR}/"
chmod +x "${TEST_WORKDIR}/buzz-deploy" "${TEST_WORKDIR}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

export BUZZ_TEST_MODE=1
export BUZZ_PROJECT_NAME="${DISPOSABLE_PROJECT}"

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
    -f deploy/compose/compose.yml \
    -f deploy/overrides/compose.images.yml \
    -f deploy/compose/compose.caddy.yml \
    -f deploy/overrides/compose.caddy.images.yml \
    config --services | grep -q "^helper$"; then
    die 4 "Helper service unexpectedly present in public topology"
  fi

  log_info "3. Testing HTTP routing through Caddy on port ${CADDY_HTTP}..."
  if ! curl -sf -H "Host: buzz.localhost" "http://127.0.0.1:${CADDY_HTTP}/_readiness" >/dev/null; then
    die 4 "Caddy proxy to relay on http://127.0.0.1:${CADDY_HTTP}/_readiness failed"
  fi

  log_info "4. Reconfiguring stack to local mode..."
  ./buzz-deploy reconfigure --non-interactive --mode local
  ./buzz-deploy restart

  # Assert Caddy container is removed
  if docker ps --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --filter "name=caddy" --format '{{.Names}}' | grep -q "caddy"; then
    die 4 "Caddy container still running after transition to local mode"
  fi

  # Assert relay is bound loopback-only
  if ! curl -sf "http://127.0.0.1:${HTTP_PORT}/_readiness" >/dev/null; then
    die 4 "Relay HTTP endpoint on 127.0.0.1:${HTTP_PORT}/_readiness not reachable after transition to local mode"
  fi

  ./buzz-deploy down
)

# Assert no residual resources remain
REMAINING_CONTAINERS="$(docker ps -a -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" 2>/dev/null || true)"
REMAINING_VOLUMES="$(docker volume ls -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" 2>/dev/null || true)"
REMAINING_NETWORKS="$(docker network ls -q --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" 2>/dev/null || true)"

if [[ -n "${REMAINING_CONTAINERS}" || -n "${REMAINING_VOLUMES}" || -n "${REMAINING_NETWORKS}" ]]; then
  echo "FAIL: Residual Docker resources found for project ${DISPOSABLE_PROJECT}" >&2
  [[ -n "${REMAINING_CONTAINERS}" ]] && echo "  Containers: ${REMAINING_CONTAINERS}" >&2
  [[ -n "${REMAINING_VOLUMES}" ]] && echo "  Volumes: ${REMAINING_VOLUMES}" >&2
  [[ -n "${REMAINING_NETWORKS}" ]] && echo "  Networks: ${REMAINING_NETWORKS}" >&2
  exit 1
fi

echo "PASS: Disposable Docker Integration Public TLS & Transition to Local verified."
