#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running utility runner unit tests ==="

source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/compose.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/utility_runner.sh"

# 1. Test image digest resolution for filesystem and minio_client
FS_DIGEST="$(get_utility_image_digest "filesystem")"
if [[ "${FS_DIGEST}" != "alpine@sha256:beefdbd8a1da6d2915566fde36db9db0b524eb737fc57cd1367effd16dc0d06d" ]]; then
  echo "FAIL: Unexpected filesystem utility digest: ${FS_DIGEST}" >&2
  exit 1
fi

MC_DIGEST="$(get_utility_image_digest "minio_client")"
if [[ "${MC_DIGEST}" != "minio/mc@sha256:a7fe349ef4bd8521fb8497f55c6042871b2ae640607cf99d9bede5e9bdf11727" ]]; then
  echo "FAIL: Unexpected minio_client utility digest: ${MC_DIGEST}" >&2
  exit 1
fi

# 2. Test mount path validation (reject non-absolute path or paths outside transaction dir)
set +e
( validate_staging_mount_path "relative/path" 2>/dev/null )
PATH_RES=$?
set -e
if [[ ${PATH_RES} -eq 0 ]]; then
  echo "FAIL: validate_staging_mount_path should reject relative path" >&2
  exit 1
fi

echo "PASS: Utility runner unit tests passed."
