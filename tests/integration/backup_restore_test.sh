#!/usr/bin/env bash
# tests/integration/backup_restore_test.sh - Docker Integration Test: Quiesced Backup & Destructive Restore with Sentinel Verification

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Backup & Destructive Restore with Sentinel Validation ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"
cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port 3000
  ./buzz-deploy up

  # 1. Seed durable sentinel data into Postgres, Redis, MinIO, and Git
  echo "Seeding data store sentinels before backup..."

  # Postgres sentinel
  ./buzz-deploy status >/dev/null
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" exec -T postgres psql -U buzz -d buzz -c "CREATE TABLE sentinel_test (id INT PRIMARY KEY, data TEXT); INSERT INTO sentinel_test VALUES (1, 'pg_sentinel_val_12345');"

  # Redis sentinel
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli SET sentinel_key redis_sentinel_val_67890' >/dev/null

  # MinIO media object sentinel
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" run --rm --no-deps helper sh -c 'echo "minio_sentinel_content_abc123" > /target/minio/buzz-media/sentinel_obj.txt'

  # Git repository sentinel
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" run --rm --no-deps helper sh -c 'mkdir -p /target/git/test_repo.git && echo "git_sentinel_ref_xyz789" > /target/git/test_repo.git/sentinel_ref'

  # 2. Take quiesced backup
  ./buzz-deploy backup create --output "${OUT_DIR}"
  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"
  ./buzz-deploy backup verify "${ARCHIVE}"

  # 3. WIPE / CORRUPT stores to prove restore is genuinely destructive and accurate
  echo "Wiping store data before destructive restore..."
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" exec -T postgres psql -U buzz -d buzz -c "DROP TABLE sentinel_test;"
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli FLUSHALL' >/dev/null
  docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" run --rm --no-deps helper sh -c 'rm -rf /target/minio/* /target/git/*'

  # 4. Perform guarded destructive restore
  echo "Executing destructive restore..."
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project "${BUZZ_PROJECT_NAME:-buzz-prod}"

  # 5. VERIFY SENTINEL DATA IN EVERY STORE POST-RESTORE
  echo "Verifying restored store sentinels..."

  # Check Postgres sentinel
  PG_VAL="$(docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" exec -T postgres psql -U buzz -d buzz -t -A -c "SELECT data FROM sentinel_test WHERE id=1;" | tr -d '\r\n')"
  if [[ "${PG_VAL}" != "pg_sentinel_val_12345" ]]; then
    echo "FAIL: Postgres restored sentinel mismatch. Expected 'pg_sentinel_val_12345', got '${PG_VAL}'" >&2
    exit 1
  fi

  # Check Redis sentinel
  REDIS_VAL="$(docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli GET sentinel_key' | tr -d '\r\n')"
  if [[ "${REDIS_VAL}" != "redis_sentinel_val_67890" ]]; then
    echo "FAIL: Redis restored sentinel mismatch. Expected 'redis_sentinel_val_67890', got '${REDIS_VAL}'" >&2
    exit 1
  fi

  # Check MinIO sentinel
  MINIO_VAL="$(docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" run --rm --no-deps helper cat /target/minio/buzz-media/sentinel_obj.txt | tr -d '\r\n')"
  if [[ "${MINIO_VAL}" != "minio_sentinel_content_abc123" ]]; then
    echo "FAIL: MinIO restored sentinel mismatch. Expected 'minio_sentinel_content_abc123', got '${MINIO_VAL}'" >&2
    exit 1
  fi

  # Check Git sentinel
  GIT_VAL="$(docker compose -p "${BUZZ_PROJECT_NAME:-buzz-prod}" run --rm --no-deps helper cat /target/git/test_repo.git/sentinel_ref | tr -d '\r\n')"
  if [[ "${GIT_VAL}" != "git_sentinel_ref_xyz789" ]]; then
    echo "FAIL: Git restored sentinel mismatch. Expected 'git_sentinel_ref_xyz789', got '${GIT_VAL}'" >&2
    exit 1
  fi

  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Backup & Destructive Restore with Sentinel Validation verified."
