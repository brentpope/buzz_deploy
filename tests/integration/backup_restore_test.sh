#!/usr/bin/env bash
# tests/integration/backup_restore_test.sh - Disposable Docker Integration Test: Backup & Destructive Restore with Sentinels

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Disposable Docker Integration: Backup & Destructive Restore with Sentinels ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-br-${TEST_UUID}"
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

  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port "${HTTP_PORT}"
  ./buzz-deploy up

  log_info "1. Seeding sentinels in PostgreSQL, Redis, MinIO, and Git..."

  # Postgres sentinel
  docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -c "CREATE TABLE sentinel_tb (id INT PRIMARY KEY, val TEXT); INSERT INTO sentinel_tb VALUES (1, 'pg_sentinel_data_999');"

  # Redis sentinel
  docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli SET sentinel_redis redis_sentinel_data_888' >/dev/null

  # MinIO object sentinel uploaded via mc client container
  S3_KEY="$(grep 'BUZZ_S3_ACCESS_KEY=' deploy/compose/.env | cut -d= -f2)"
  S3_SEC="$(grep 'BUZZ_S3_SECRET_KEY=' deploy/compose/.env | cut -d= -f2)"
  S3_BUCKET="$(grep 'BUZZ_S3_BUCKET=' deploy/compose/.env | cut -d= -f2)"

  MC_IMG="$(python3 -c 'import json; print(json.load(open("deploy/upstream.lock.json"))["utilities"]["minio_client"]["runtime"])')"
  FS_IMG="$(python3 -c 'import json; print(json.load(open("deploy/upstream.lock.json"))["utilities"]["filesystem"]["runtime"])')"
  NET_NAME="${DISPOSABLE_PROJECT}_buzz-net"
  GIT_VOL="${DISPOSABLE_PROJECT}_buzz-git-data"

  STAGING_TMP="$(mktemp -d)"
  echo "minio_sentinel_data_777" > "${STAGING_TMP}/sentinel.txt"

  docker run --rm --read-only --network "${NET_NAME}" -v "${STAGING_TMP}:/staging:ro" "${MC_IMG}" sh -c "
    mc alias set myminio http://minio:9000 '${S3_KEY}' '${S3_SEC}' >/dev/null &&
    mc cp /staging/sentinel.txt myminio/'${S3_BUCKET}'/sentinel.txt
  "
  rm -rf "${STAGING_TMP}"

  # Git sentinel (bare repository created in buzz-git-data volume)
  docker run --rm --read-only -v "${GIT_VOL}:/target/volume:rw" "${FS_IMG}" sh -c "
    mkdir -p /target/volume/test_repo.git &&
    cd /target/volume/test_repo.git &&
    git init --bare &&
    echo 'git_sentinel_ref_666' > /target/volume/test_repo.git/sentinel_ref
  "

  log_info "2. Creating quiesced backup..."
  ./buzz-deploy backup create --output "${OUT_DIR}"
  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"
  ./buzz-deploy backup verify "${ARCHIVE}"

  log_info "3. Testing invalid archive restore while stack is live (assert zero mutation)..."
  INVALID_ARCHIVE="${OUT_DIR}/invalid-attack.tar.gz"
  echo "malicious_content" > "${INVALID_ARCHIVE}"

  set +e
  ./buzz-deploy restore "${INVALID_ARCHIVE}" --confirm-project "${DISPOSABLE_PROJECT}" 2>/dev/null
  INV_RES=$?
  set -e

  if [[ ${INV_RES} -eq 0 ]]; then
    die 4 "Invalid archive restore should have been rejected by preflight barrier"
  fi

  # Assert live stack sentinels are untouched after invalid restore attempt
  PG_VAL_CHECK="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -t -A -c "SELECT val FROM sentinel_tb WHERE id=1;" | tr -d '\r\n')"
  if [[ "${PG_VAL_CHECK}" != "pg_sentinel_data_999" ]]; then
    die 4 "Invalid archive restore altered PostgreSQL live data!"
  fi

  log_info "4. Wiping store data before destructive restore..."
  docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -c "DROP TABLE sentinel_tb;"
  docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli FLUSHALL' >/dev/null

  docker run --rm --read-only -v "${GIT_VOL}:/target/volume:rw" "${FS_IMG}" sh -c "
    rm -rf /target/volume/*
  "

  log_info "5. Executing destructive restore from valid archive..."
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project "${DISPOSABLE_PROJECT}"

  log_info "6. Verifying restored sentinels across all stores..."
  # PostgreSQL check
  PG_REST="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -t -A -c "SELECT val FROM sentinel_tb WHERE id=1;" | tr -d '\r\n')"
  if [[ "${PG_REST}" != "pg_sentinel_data_999" ]]; then
    die 4 "Postgres sentinel restoration failed. Got '${PG_REST}'"
  fi

  # Redis check
  REDIS_REST="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli GET sentinel_redis' | tr -d '\r\n')"
  if [[ "${REDIS_REST}" != "redis_sentinel_data_888" ]]; then
    die 4 "Redis sentinel restoration failed. Got '${REDIS_REST}'"
  fi

  # MinIO check
  STAGING_OUT="$(mktemp -d)"
  docker run --rm --read-only --network "${NET_NAME}" -v "${STAGING_OUT}:/staging:rw" "${MC_IMG}" sh -c "
    mc alias set myminio http://minio:9000 '${S3_KEY}' '${S3_SEC}' >/dev/null &&
    mc cp myminio/'${S3_BUCKET}'/sentinel.txt /staging/sentinel.txt
  "
  MINIO_REST="$(cat "${STAGING_OUT}/sentinel.txt" | tr -d '\r\n')"
  rm -rf "${STAGING_OUT}"
  if [[ "${MINIO_REST}" != "minio_sentinel_data_777" ]]; then
    die 4 "MinIO sentinel restoration failed. Got '${MINIO_REST}'"
  fi

  # Git check
  GIT_REST="$(docker run --rm --read-only -v "${GIT_VOL}:/target/volume:ro" "${FS_IMG}" cat /target/volume/test_repo.git/sentinel_ref | tr -d '\r\n')"
  if [[ "${GIT_REST}" != "git_sentinel_ref_666" ]]; then
    die 4 "Git sentinel restoration failed. Got '${GIT_REST}'"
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

echo "PASS: Disposable Docker Integration Backup & Destructive Restore verified with zero resource leaks."
