#!/usr/bin/env bash
# tests/integration/upgrade_test.sh - Disposable Docker Integration Test: Upgrade Failure & Journal Drill

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"
source "${SCRIPT_DIR}/tests/integration/test_launcher.sh"

echo "=== Running Disposable Docker Integration: Upgrade Failure Drill ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-upg-${TEST_UUID}"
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

create_test_installation "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}"

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${TEST_WORKDIR}"

  log_info "1. Initializing and starting active deployment lock A..."
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port "${HTTP_PORT}"
  ./buzz-deploy up

  ACTIVE_COMMIT_A="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"
  cp .buzz-deploy/active-lock.json "${TEST_WORKDIR}/active-A.json"
  ACTIVE_SHA_A="$(sha256sum "${TEST_WORKDIR}/active-A.json" | awk '{print $1}')"

  log_info "2. Seeding all four persistent stores under active A..."
  docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -c "CREATE TABLE upgrade_sentinel (id INT PRIMARY KEY, val TEXT); INSERT INTO upgrade_sentinel VALUES (1, 'upgrade_pg_A');"
  docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli SET upgrade_redis upgrade_redis_A' >/dev/null
  MC_IMG="$(python3 -c 'import json; print(json.load(open("deploy/upstream.lock.json"))["utilities"]["minio_client"]["runtime"])')"
  FS_IMG="$(python3 -c 'import json; print(json.load(open("deploy/upstream.lock.json"))["utilities"]["filesystem"]["runtime"])')"
  NET_NAME="$(resolve_single_project_resource "${DISPOSABLE_PROJECT}" networks production)"
  GIT_VOL="$(resolve_single_project_resource "${DISPOSABLE_PROJECT}" volumes git)"
  MINIO_SEED="${TEST_WORKDIR}/upgrade-minio-seed"
  mkdir -p "${MINIO_SEED}"
  printf '%s\n' upgrade_minio_A > "${MINIO_SEED}/upgrade-sentinel.txt"
  run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${MINIO_SEED}" ro "${MC_IMG}" \
    "${TEST_WORKDIR}/deploy/compose/.env" minio-restore "${DISPOSABLE_PROJECT}"
  rm -rf -- "${MINIO_SEED}"
  docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --network none \
    -v "${GIT_VOL}:/target/volume:rw" "${FS_IMG}" sh -c \
    "mkdir -p /target/volume/upgrade.git && printf '%s\n' upgrade_git_A > /target/volume/upgrade.git/sentinel"

  log_info "3. Modifying target repository lock B to point to non-existent image digest..."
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

  log_info "4. Executing upgrade apply (expecting target pull/readiness failure)..."
  set +e
  UPG_OUTPUT="$(./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}" 2>&1)"
  UPG_RES=$?
  set -e
  printf '%s\n' "${UPG_OUTPUT}"

  if [[ ${UPG_RES} -eq 0 ]]; then
    die 4 "Upgrade apply should have failed for invalid target image"
  fi

  log_info "5. Verifying pre-upgrade backup archive exists and is verified against A..."
  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz 2>/dev/null | head -n 1)"
  if [[ -z "${ARCHIVE}" || ! -f "${ARCHIVE}" ]]; then
    die 4 "Pre-upgrade backup archive was not produced!"
  fi
  ./buzz-deploy backup verify "${ARCHIVE}"
  ARCHIVE_LOCK_SHA="$(python3 - "${ARCHIVE}" <<'EOF'
import hashlib, sys, tarfile
with tarfile.open(sys.argv[1], "r:*") as archive:
    source = archive.extractfile("metadata/source-lock.json")
    assert source is not None
    print(hashlib.sha256(source.read()).hexdigest())
EOF
)"
  [[ "${ARCHIVE_LOCK_SHA}" == "${ACTIVE_SHA_A}" ]] || die 4 "Failed-target archive is not bound to active A."

  log_info "6. Verifying active lock remains A, A is running, and recovery journal exists..."
  ACTIVE_COMMIT_AFTER="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"
  if [[ "${ACTIVE_COMMIT_AFTER}" != "${ACTIVE_COMMIT_A}" ]]; then
    die 4 "Active lock was improperly mutated on failed upgrade! Got ${ACTIVE_COMMIT_AFTER}, expected ${ACTIVE_COMMIT_A}"
  fi

  if [[ ! -f ".buzz-deploy/upgrade-in-progress.json" ]]; then
    die 4 "Upgrade journal .buzz-deploy/upgrade-in-progress.json missing after failed upgrade!"
  fi
  JOURNAL_PHASE="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/upgrade-in-progress.json"))["phase"])')"
  [[ "${JOURNAL_PHASE}" == "RECOVERED_ACTIVE" ]] || die 4 "Expected RECOVERED_ACTIVE journal, got ${JOURNAL_PHASE}."
  cmp "${TEST_WORKDIR}/active-A.json" .buzz-deploy/active-lock.json
  ./buzz-deploy status >/dev/null

  log_info "7. Verifying ordinary 'up' refuses while upgrade journal exists..."
  set +e
  ./buzz-deploy up 2>/dev/null
  UP_RES=$?
  set -e

  if [[ ${UP_RES} -eq 0 ]]; then
    die 4 "Ordinary 'up' should have been refused while upgrade journal exists"
  fi

  log_info "8. Restoring the A-bound archive while target B remains checked out..."
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project "${DISPOSABLE_PROJECT}"
  cmp "${TEST_WORKDIR}/active-A.json" .buzz-deploy/active-lock.json
  [[ ! -e .buzz-deploy/upgrade-in-progress.json ]] || die 4 "Successful A restore did not clear the failed-B journal."

  PG_VALUE="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -t -A -c "SELECT val FROM upgrade_sentinel WHERE id=1;" | tr -d '\r\n')"
  [[ "${PG_VALUE}" == "upgrade_pg_A" ]] || die 4 "PostgreSQL A sentinel restore failed."
  REDIS_VALUE="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli GET upgrade_redis' | tr -d '\r\n')"
  [[ "${REDIS_VALUE}" == "upgrade_redis_A" ]] || die 4 "Redis A sentinel restore failed."
  MINIO_VERIFY="${TEST_WORKDIR}/upgrade-minio-verify"
  mkdir -p "${MINIO_VERIFY}"
  run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${MINIO_VERIFY}" rw "${MC_IMG}" \
    "${TEST_WORKDIR}/deploy/compose/.env" minio-backup "${DISPOSABLE_PROJECT}"
  [[ "$(tr -d '\r\n' < "${MINIO_VERIFY}/upgrade-sentinel.txt")" == "upgrade_minio_A" ]] || die 4 "MinIO A sentinel restore failed."
  rm -rf -- "${MINIO_VERIFY}"
  GIT_VALUE="$(docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --cap-drop ALL --network none -v "${GIT_VOL}:/target/volume:ro" "${FS_IMG}" cat /target/volume/upgrade.git/sentinel | tr -d '\r\n')"
  [[ "${GIT_VALUE}" == "upgrade_git_A" ]] || die 4 "Git A sentinel restore failed."
  docker compose -p "${DISPOSABLE_PROJECT}" restart redis
  REDIS_VALUE="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli GET upgrade_redis' | tr -d '\r\n')"
  [[ "${REDIS_VALUE}" == "upgrade_redis_A" ]] || die 4 "Redis AOF sentinel failed after recovered A restart."
)

cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}"
rm -rf "${TEST_WORKDIR}" "${OUT_DIR}"
CLEANUP_COMPLETE=1

echo "PASS: Disposable Docker Integration Upgrade Failure Drill verified."
