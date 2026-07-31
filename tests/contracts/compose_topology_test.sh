#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running compose topology contract tests ==="

# 1. Verify helper is absent from every Compose file
for f in deploy/compose/compose.yml deploy/compose/compose.caddy.yml deploy/overrides/compose.images.yml deploy/overrides/compose.caddy.images.yml deploy/overrides/compose.local.yml; do
  if grep -q "helper:" "${SCRIPT_DIR}/${f}"; then
    echo "FAIL: helper service found in ${f}" >&2
    exit 1
  fi
done

# 2. Render local compose config and verify exact service set
TMP_ENV="$(mktemp)"
cat <<EOF > "${TMP_ENV}"
EXPOSURE_MODE=local
POSTGRES_USER=buzz
POSTGRES_DB=buzz
POSTGRES_PASSWORD=testpass
REDIS_PASSWORD=testpass
BUZZ_S3_ACCESS_KEY=testkey
BUZZ_S3_SECRET_KEY=testsecret
BUZZ_S3_BUCKET=buzz-media
RELAY_OWNER_PUBKEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
BUZZ_HTTP_PORT=3000
BUZZ_DOMAIN=buzz.localhost
EOF

LOCAL_SVCS="$(docker compose -p test-top --env-file "${TMP_ENV}" -f "${SCRIPT_DIR}/deploy/compose/compose.yml" -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" config --services | sort | tr '\n' ' ' | xargs)"

if [[ "${LOCAL_SVCS}" != "minio minio-init postgres redis relay" ]]; then
  echo "FAIL: Expected local services 'minio minio-init postgres redis relay', got '${LOCAL_SVCS}'" >&2
  rm -f "${TMP_ENV}"
  exit 1
fi

# 3. Render public-tls compose config and verify exact service set
PUBLIC_SVCS="$(docker compose -p test-top --env-file "${TMP_ENV}" -f "${SCRIPT_DIR}/deploy/compose/compose.yml" -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" -f "${SCRIPT_DIR}/deploy/compose/compose.caddy.yml" -f "${SCRIPT_DIR}/deploy/overrides/compose.caddy.images.yml" config --services | sort | tr '\n' ' ' | xargs)"

if [[ "${PUBLIC_SVCS}" != "caddy minio minio-init postgres redis relay" ]]; then
  echo "FAIL: Expected public-tls services 'caddy minio minio-init postgres redis relay', got '${PUBLIC_SVCS}'" >&2
  rm -f "${TMP_ENV}"
  exit 1
fi

rm -f "${TMP_ENV}"

echo "PASS: Compose topology contracts verified."
