#!/usr/bin/env bash
# tests/integration/backup_restore_test.sh - Disposable Docker Integration Test: Backup & Destructive Restore with Sentinels

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"
source "${SCRIPT_DIR}/tests/integration/test_launcher.sh"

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

create_test_installation "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}"

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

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
  S3_SECRET="$(sed -n 's/^BUZZ_S3_SECRET_KEY=//p' deploy/compose/.env)"

  MC_IMG="$(python3 -c 'import json; print(json.load(open("deploy/upstream.lock.json"))["utilities"]["minio_client"]["runtime"])')"
  FS_IMG="$(python3 -c 'import json; print(json.load(open("deploy/upstream.lock.json"))["utilities"]["filesystem"]["runtime"])')"
  NET_NAME="$(resolve_single_project_resource "${DISPOSABLE_PROJECT}" networks production)"
  GIT_VOL="$(resolve_single_project_resource "${DISPOSABLE_PROJECT}" volumes git)"

  STAGING_TMP="${TEST_WORKDIR}/mc-seed"
  mkdir -p "${STAGING_TMP}"
  echo "minio_sentinel_data_777" > "${STAGING_TMP}/sentinel.txt"
  dd if=/dev/zero of="${STAGING_TMP}/utility-inspection.bin" bs=1M count=64 status=none

  run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${STAGING_TMP}" ro "${MC_IMG}" \
    "${TEST_WORKDIR}/deploy/compose/.env" minio-restore "${DISPOSABLE_PROJECT}"
  rm -rf "${STAGING_TMP}"

  # Git sentinel (bare repository created in buzz-git-data volume)
  docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --network none -v "${GIT_VOL}:/target/volume:rw" "${FS_IMG}" sh -c "
    mkdir -p /target/volume/test_repo.git &&
    echo 'git_sentinel_ref_666' > /target/volume/test_repo.git/sentinel_ref
  "

  log_info "2. Creating quiesced backup..."
  BACKUP_OUTPUT="${TEST_WORKDIR}/backup-output.log"
  ./buzz-deploy backup create --output "${OUT_DIR}" >"${BACKUP_OUTPUT}" 2>&1 &
  BACKUP_PID=$!
  UTILITY_CONTAINER=""
  for _ in $(seq 1 1000); do
    UTILITY_CONTAINER="$(docker ps -q \
      --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" \
      --filter "label=com.buzz.utility.operation=minio-backup" | head -n 1)"
    [[ -n "${UTILITY_CONTAINER}" ]] && break
    if ! kill -0 "${BACKUP_PID}" 2>/dev/null; then
      break
    fi
    sleep 0.02
  done
  if [[ -z "${UTILITY_CONTAINER}" ]]; then
    backup_early_status=0
    wait "${BACKUP_PID}" || backup_early_status=$?
    if [[ ${backup_early_status} -ne 0 ]]; then
      sed -n '1,240p' "${BACKUP_OUTPUT}" >&2
    fi
    die 4 "Could not observe the MinIO utility container for metadata inspection."
  fi
  UTILITY_INSPECT="$(docker inspect "${UTILITY_CONTAINER}")"
  UTILITY_HOST_PID="$(docker inspect --format '{{.State.Pid}}' "${UTILITY_CONTAINER}")"
  UTILITY_CMDLINE="$(tr '\0' ' ' < "/proc/${UTILITY_HOST_PID}/cmdline")"
  wait "${BACKUP_PID}"
  if grep -Fq "${S3_SECRET}" "${BACKUP_OUTPUT}"; then
    die 4 "MinIO fixture secret appeared in backup output."
  fi
  if [[ "${UTILITY_INSPECT}" == *"${S3_SECRET}"* || "${UTILITY_CMDLINE}" == *"${S3_SECRET}"* ]]; then
    die 4 "MinIO fixture secret appeared in Docker inspect metadata or /proc cmdline."
  fi
  if [[ "${UTILITY_INSPECT}" != *"/opt/buzz/utility-entrypoint.sh"* || "${UTILITY_INSPECT}" != *"minio-backup"* ]]; then
    die 4 "Observed MinIO utility did not use the fixed operation command."
  fi
  sed -n '1,240p' "${BACKUP_OUTPUT}"
  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"
  ./buzz-deploy backup verify "${ARCHIVE}"

  ARCHIVE_SCAN="${TEST_WORKDIR}/archive-scan"
  mkdir -p "${ARCHIVE_SCAN}"
  tar -xzf "${ARCHIVE}" -C "${ARCHIVE_SCAN}"
  if find "${ARCHIVE_SCAN}" -type f ! -path '*/payload/config.env' -print0 \
    | xargs -0 grep -lF "${S3_SECRET}" | grep -q .; then
    die 4 "MinIO fixture secret appeared outside payload/config.env archive semantics."
  fi
  rm -rf -- "${ARCHIVE_SCAN}"

  log_info "3. Building structurally valid adversarial archives..."
  INVALID_MODE_ARCHIVE="${OUT_DIR}/invalid-mode.tar.gz"
  INVALID_CONFIG_ARCHIVE="${OUT_DIR}/invalid-config.tar.gz"
  PUBLIC_ARCHIVE="${OUT_DIR}/public-without-local-consent.tar.gz"
  python3 - "${ARCHIVE}" "${INVALID_MODE_ARCHIVE}" "${INVALID_CONFIG_ARCHIVE}" "${PUBLIC_ARCHIVE}" <<'EOF'
import hashlib, json, os, shutil, sys, tarfile, tempfile

source, invalid_mode_out, invalid_config_out, public_out = sys.argv[1:]
base = tempfile.mkdtemp(prefix="buzz-adversarial-archive.")
with tarfile.open(source, "r:*") as archive:
    archive.extractall(base)

media = {
    "metadata/caddy-data-inventory.json": "application/json",
    "metadata/caddy-config-inventory.json": "application/json",
    "payload/caddy-data.volume.tar": "application/x-tar",
    "payload/caddy-config.volume.tar": "application/x-tar",
}

def rewrite_component(stage, manifest, rel):
    path = os.path.join(stage, rel)
    with open(path, "rb") as source_file:
        content = source_file.read()
    prior = manifest["components"].get(rel, {})
    manifest["components"][rel] = {
        "media_type": media.get(rel, prior.get("media_type")),
        "size_bytes": len(content),
        "sha256": hashlib.sha256(content).hexdigest(),
    }

def emit(stage, output):
    with tarfile.open(output, "w:gz") as archive:
        for root, _, files in os.walk(stage):
            for name in sorted(files):
                full = os.path.join(root, name)
                archive.add(full, arcname=os.path.relpath(full, stage), recursive=False)

mode_stage = base + "-mode"
shutil.copytree(base, mode_stage)
with open(os.path.join(mode_stage, "manifest.json")) as source_file:
    manifest = json.load(source_file)
manifest["exposure_mode"] = "attacker-mode"
with open(os.path.join(mode_stage, "manifest.json"), "w") as output:
    json.dump(manifest, output)
emit(mode_stage, invalid_mode_out)

config_stage = base + "-config"
shutil.copytree(base, config_stage)
config_path = os.path.join(config_stage, "payload/config.env")
with open(config_path) as source_file:
    config = source_file.read().replace("BUZZ_DOMAIN=127.0.0.1", "BUZZ_DOMAIN=0.0.0.0")
with open(config_path, "w") as output:
    output.write(config)
with open(os.path.join(config_stage, "manifest.json")) as source_file:
    manifest = json.load(source_file)
rewrite_component(config_stage, manifest, "payload/config.env")
with open(os.path.join(config_stage, "manifest.json"), "w") as output:
    json.dump(manifest, output)
emit(config_stage, invalid_config_out)

public_stage = base + "-public"
shutil.copytree(base, public_stage)
config_path = os.path.join(public_stage, "payload/config.env")
with open(config_path) as source_file:
    config = source_file.read()
replacements = {
    "EXPOSURE_MODE=local": "EXPOSURE_MODE=public-tls",
    "BUZZ_DOMAIN=127.0.0.1": "BUZZ_DOMAIN=restore.example.com",
    next(line for line in config.splitlines() if line.startswith("RELAY_URL=")): "RELAY_URL=wss://restore.example.com",
    next(line for line in config.splitlines() if line.startswith("BUZZ_MEDIA_BASE_URL=")): "BUZZ_MEDIA_BASE_URL=https://restore.example.com/media",
    "BUZZ_MEDIA_SERVER_DOMAIN=127.0.0.1": "BUZZ_MEDIA_SERVER_DOMAIN=restore.example.com",
    next(line for line in config.splitlines() if line.startswith("BUZZ_CORS_ORIGINS=")): "BUZZ_CORS_ORIGINS=https://restore.example.com",
}
for old, new in replacements.items():
    config = config.replace(old, new)
with open(config_path, "w") as output:
    output.write(config)
for name in ("caddy-data", "caddy-config"):
    inventory = os.path.join(public_stage, f"metadata/{name}-inventory.json")
    with open(inventory, "w") as output:
        json.dump({"volume_format_version": 1}, output)
    payload = os.path.join(public_stage, f"payload/{name}.volume.tar")
    with tarfile.open(payload, "w"):
        pass
with open(os.path.join(public_stage, "manifest.json")) as source_file:
    manifest = json.load(source_file)
manifest["exposure_mode"] = "public-tls"
manifest["stores"]["caddy"] = {"volume_format_version": 1}
for rel in ["payload/config.env", *media]:
    rewrite_component(public_stage, manifest, rel)
with open(os.path.join(public_stage, "manifest.json"), "w") as output:
    json.dump(manifest, output)
emit(public_stage, public_out)

for path in (base, mode_stage, config_stage, public_stage):
    shutil.rmtree(path)
EOF

  assert_live_sentinels() {
    local context="$1"
    local value
    value="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T postgres psql -U buzz -d buzz -t -A -c "SELECT val FROM sentinel_tb WHERE id=1;" | tr -d '\r\n')"
    [[ "${value}" == "pg_sentinel_data_999" ]] || die 4 "${context}: PostgreSQL sentinel changed."
    value="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli GET sentinel_redis' | tr -d '\r\n')"
    [[ "${value}" == "redis_sentinel_data_888" ]] || die 4 "${context}: Redis sentinel changed."
    local check_dir="${TEST_WORKDIR}/minio-check-${RANDOM}"
    mkdir -p "${check_dir}"
    run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${check_dir}" rw "${MC_IMG}" \
      "${TEST_WORKDIR}/deploy/compose/.env" minio-backup "${DISPOSABLE_PROJECT}"
    value="$(tr -d '\r\n' < "${check_dir}/sentinel.txt")"
    rm -rf -- "${check_dir}"
    [[ "${value}" == "minio_sentinel_data_777" ]] || die 4 "${context}: MinIO sentinel changed."
    value="$(docker run --rm --platform "${NATIVE_PLATFORM}" --read-only --security-opt no-new-privileges:true --cap-drop ALL --network none -v "${GIT_VOL}:/target/volume:ro" "${FS_IMG}" cat /target/volume/test_repo.git/sentinel_ref | tr -d '\r\n')"
    [[ "${value}" == "git_sentinel_ref_666" ]] || die 4 "${context}: Git sentinel changed."
  }

  assert_rejected_without_mutation() {
    local candidate="$1"
    local label="$2"
    local before after status
    before="$(docker ps -a --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --format '{{.ID}} {{.State}}' | sort; docker volume ls --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --format '{{.Name}}' | sort; docker network ls --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --format '{{.ID}}' | sort)"
    set +e
    ./buzz-deploy restore "${candidate}" --confirm-project "${DISPOSABLE_PROJECT}" >/dev/null 2>&1
    status=$?
    set -e
    [[ ${status} -eq 4 ]] || die 4 "${label}: unsafe archive exited ${status}, expected 4."
    after="$(docker ps -a --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --format '{{.ID}} {{.State}}' | sort; docker volume ls --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --format '{{.Name}}' | sort; docker network ls --filter "label=com.docker.compose.project=${DISPOSABLE_PROJECT}" --format '{{.ID}}' | sort)"
    [[ "${before}" == "${after}" ]] || die 4 "${label}: Docker resource identity/status changed before rejection."
    assert_live_sentinels "${label}"
  }

  assert_rejected_without_mutation "${INVALID_MODE_ARCHIVE}" "unsupported mode"
  assert_rejected_without_mutation "${INVALID_CONFIG_ARCHIVE}" "invalid staged config"
  assert_rejected_without_mutation "${PUBLIC_ARCHIVE}" "public archive without local plan/consent"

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
  ./buzz-deploy restart
  REDIS_AFTER_RESTART="$(docker compose -p "${DISPOSABLE_PROJECT}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli GET sentinel_redis' | tr -d '\r\n')"
  if [[ "${REDIS_AFTER_RESTART}" != "redis_sentinel_data_888" ]]; then
    die 4 "Redis AOF sentinel did not persist after restored-container restart. Got '${REDIS_AFTER_RESTART}'"
  fi

  # MinIO check
  STAGING_OUT="${TEST_WORKDIR}/mc-verify"
  mkdir -p "${STAGING_OUT}"
  run_test_minio_client "${NATIVE_PLATFORM}" "${NET_NAME}" "${STAGING_OUT}" rw "${MC_IMG}" \
    "${TEST_WORKDIR}/deploy/compose/.env" minio-backup "${DISPOSABLE_PROJECT}"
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
