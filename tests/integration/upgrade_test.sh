#!/usr/bin/env bash
# tests/integration/upgrade_test.sh - Disposable Docker Integration Test: Upgrade Failure & Journal Drill

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Disposable Docker Integration: Upgrade Failure Drill ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-upg-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
TEST_WORKDIR="$(mktemp -d)"
OUT_DIR="$(mktemp -d)"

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
      mode="$(grep '^EXPOSURE_MODE=' "${TEST_WORKDIR}/deploy/compose/.env" | cut -d= -f2 || echo "local")"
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
  rm -rf "${TEST_WORKDIR}" "${OUT_DIR:-}" 2>/dev/null || true
}
trap cleanup_docker_resources EXIT INT TERM

cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${TEST_WORKDIR}/"
chmod +x "${TEST_WORKDIR}/buzz-deploy" "${TEST_WORKDIR}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

export BUZZ_TEST_MODE=1
export BUZZ_PROJECT_NAME="${DISPOSABLE_PROJECT}"

(
  cd "${TEST_WORKDIR}"

  log_info "1. Initializing and starting active deployment lock A..."
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port "${HTTP_PORT}"
  ./buzz-deploy up

  ACTIVE_COMMIT_A="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"

  log_info "2. Modifying target repository lock B to point to non-existent image digest..."
  python3 -c '
import json
with open("deploy/upstream.lock.json") as f:
    d = json.load(f)
d["upstream"]["commit"] = "ffffffffffffffffffffffffffffffffffffffff"
d["images"]["postgres"]["runtime"] = "postgres@sha256:0000000000000000000000000000000000000000000000000000000000000000"
with open("deploy/upstream.lock.json", "w") as f:
    json.dump(d, f, indent=2)
'

  # Update compose.images.yml to match modified lock
  python3 -c '
with open("deploy/overrides/compose.images.yml", "w") as f:
    f.write("""services:
  relay:
    image: ghcr.io/block/buzz@sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6
  postgres:
    image: postgres@sha256:0000000000000000000000000000000000000000000000000000000000000000
  redis:
    image: redis@sha256:e7723ff73d963f5cc6d9c4643ea3d989527a402a319239054e9472a7fb9219a2
  minio:
    image: minio/minio@sha256:14cea493d9a34af32f524e538b8346cf79f3321eff8e708c1e2960462bd8936e
  minio-init:
    image: minio/mc@sha256:a7fe349ef4bd8521fb8497f55c6042871b2ae640607cf99d9bede5e9bdf11727
""")
'

  # Re-calculate hash in lock file for compose.images.yml and files
  python3 -c '
import json, hashlib
with open("deploy/upstream.lock.json") as f:
    d = json.load(f)
for entry in d["files"]:
    with open(entry["destination"], "rb") as fp:
        entry["sha256"] = hashlib.sha256(fp.read()).hexdigest()
with open("deploy/upstream.lock.json", "w") as f:
    json.dump(d, f, indent=2)
'

  log_info "3. Executing upgrade apply (expecting target pull/readiness failure)..."
  set +e
  ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}" 2>/dev/null
  UPG_RES=$?
  set -e

  if [[ ${UPG_RES} -eq 0 ]]; then
    die 4 "Upgrade apply should have failed for invalid target image"
  fi

  log_info "4. Verifying pre-upgrade backup archive exists and is verified..."
  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz 2>/dev/null | head -n 1)"
  if [[ -z "${ARCHIVE}" || ! -f "${ARCHIVE}" ]]; then
    die 4 "Pre-upgrade backup archive was not produced!"
  fi
  ./buzz-deploy backup verify "${ARCHIVE}"

  log_info "5. Verifying active lock remains A and upgrade journal exists..."
  ACTIVE_COMMIT_AFTER="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"
  if [[ "${ACTIVE_COMMIT_AFTER}" != "${ACTIVE_COMMIT_A}" ]]; then
    die 4 "Active lock was improperly mutated on failed upgrade! Got ${ACTIVE_COMMIT_AFTER}, expected ${ACTIVE_COMMIT_A}"
  fi

  if [[ ! -f ".buzz-deploy/upgrade-in-progress.json" ]]; then
    die 4 "Upgrade journal .buzz-deploy/upgrade-in-progress.json missing after failed upgrade!"
  fi

  log_info "6. Verifying ordinary 'up' refuses while upgrade journal exists..."
  set +e
  ./buzz-deploy up 2>/dev/null
  UP_RES=$?
  set -e

  if [[ ${UP_RES} -eq 0 ]]; then
    die 4 "Ordinary 'up' should have been refused while upgrade journal exists"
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

echo "PASS: Disposable Docker Integration Upgrade Failure Drill verified."
