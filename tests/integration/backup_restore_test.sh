#!/usr/bin/env bash
# tests/integration/backup_restore_test.sh - Disposable Docker Integration Test: Backup & Destructive Restore with Sentinels

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"

echo "=== Running Disposable Docker Integration: Backup & Destructive Restore with Sentinels ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-br-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
TEST_WORKDIR="$(mktemp -d)"
OUT_DIR="$(mktemp -d)"
NATIVE_PLATFORM="$(get_docker_platform)"
CLEANUP_COMPLETE=0

cleanup_docker_resources() {
  local original_status=$?
  local cleanup_status=0
  trap - EXIT INT TERM
  if [[ ${CLEANUP_COMPLETE} -eq 0 ]]; then
    cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}" || cleanup_status=1
    rm -rf "${TEST_WORKDIR}" "${OUT_DIR}" || cleanup_status=1
  fi
  if [[ ${original_status} -ne 0 ]]; then
    exit "${original_status}"
  fi
  exit "${cleanup_status}"
}
trap cleanup_docker_resources EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
  NET_NAME="$(resolve_single_project_resource "${DISPOSABLE_PROJECT}" networks production)"
  GIT_VOL="$(resolve_single_project_resource "${DISPOSABLE_PROJECT}" volumes git)"

  STAGING_TMP="${TEST_WORKDIR}/mc-seed"
  mkdir -p "${STAGING_TMP}"
  echo "minio_sentinel_data_777" > "${STAGING_TMP}/sentinel.txt"

  run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${STAGING_TMP}" ro "${MC_IMG}" "
    mc alias set myminio http://minio:9000 '${S3_KEY}' '${S3_SEC}' >/dev/null &&
    mc cp /staging/sentinel.txt myminio/'${S3_BUCKET}'/sentinel.txt
  "
  rm -rf "${STAGING_TMP}"

  # Git sentinel (bare repository created in buzz-git-data volume)
  docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --network none -v "${GIT_VOL}:/target/volume:rw" "${FS_IMG}" sh -c "
    mkdir -p /target/volume/test_repo.git &&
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

  docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --network none -v "${GIT_VOL}:/target/volume:rw" "${FS_IMG}" sh -c "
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
  STAGING_OUT="${TEST_WORKDIR}/mc-verify"
  mkdir -p "${STAGING_OUT}"
  run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${STAGING_OUT}" rw "${MC_IMG}" "
    mc alias set myminio http://minio:9000 '${S3_KEY}' '${S3_SEC}' >/dev/null &&
    mc cp myminio/'${S3_BUCKET}'/sentinel.txt /staging/sentinel.txt
  "
  MINIO_REST="$(cat "${STAGING_OUT}/sentinel.txt" | tr -d '\r\n')"
  rm -rf "${STAGING_OUT}"
  if [[ "${MINIO_REST}" != "minio_sentinel_data_777" ]]; then
    die 4 "MinIO sentinel restoration failed. Got '${MINIO_REST}'"
  fi

  # Git check
  GIT_REST="$(docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --cap-drop ALL --network none -v "${GIT_VOL}:/target/volume:ro" "${FS_IMG}" cat /target/volume/test_repo.git/sentinel_ref | tr -d '\r\n')"
  if [[ "${GIT_REST}" != "git_sentinel_ref_666" ]]; then
    die 4 "Git sentinel restoration failed. Got '${GIT_REST}'"
  fi

  ./buzz-deploy down
)

cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}"
rm -rf "${TEST_WORKDIR}" "${OUT_DIR}"
CLEANUP_COMPLETE=1

echo "PASS: Disposable Docker Integration Backup & Destructive Restore verified with zero resource leaks."
