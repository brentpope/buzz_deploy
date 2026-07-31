#!/usr/bin/env bash
# tests/integration/arm64_emulation_test.sh - Docker Integration Test: QEMU / arm64 Execution Gate

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: QEMU / arm64 Runtime Container Gate ==="

if ! command -v docker >/dev/null 2>&1; then
  echo "FAIL: Docker executable not found on host." >&2
  exit 3
fi

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"

# 1. Verify arm64 manifest & run arm64 probes for all locked images
python3 - "${LOCK_FILE}" << 'EOF'
import json, subprocess, sys

lock_file = sys.argv[1]
with open(lock_file) as f:
    data = json.load(f)

images = data.get("images", {})
utilities = data.get("utilities", {})

all_items = {}
all_items.update(images)
all_items.update(utilities)

for name, details in all_items.items():
    rt = details.get("runtime")
    platforms = details.get("platforms", [])
    if "linux/arm64" not in platforms:
        print(f"FAIL: {name} lock entry missing linux/arm64 platform")
        sys.exit(1)

    print(f"Probing arm64 container execution for {name} ({rt[:35]}...)...")
    if name == "redis":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "redis-cli", "--version"]
    elif name == "relay":
        cmd = ["docker", "run", "--rm", "--entrypoint", "/usr/local/bin/buzz-admin", "--platform", "linux/arm64", rt, "--help"]
    elif name == "postgres":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "postgres", "--version"]
    elif name == "caddy":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "caddy", "version"]
    elif name == "minio-init" or name == "minio_client":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "mc", "--version"]
    elif name == "filesystem":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "uname", "-m"]
    elif name == "minio":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "minio", "--version"]
    else:
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "echo", "arm64_ok"]

    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        print(f"FAIL: arm64 probe failed for {name}: {res.stderr}")
        sys.exit(1)

print("OK: All locked runtime & utility images executed under arm64 QEMU successfully.")
EOF

# 2. Render arm64 Compose topology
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
EOF

CREATED_ENV=0
if [[ ! -f "${SCRIPT_DIR}/deploy/compose/.env" ]]; then
  cp "${TMP_ENV}" "${SCRIPT_DIR}/deploy/compose/.env"
  CREATED_ENV=1
fi

DOCKER_DEFAULT_PLATFORM=linux/arm64 docker compose -p test-arm64 --env-file "${TMP_ENV}" \
  -f "${SCRIPT_DIR}/deploy/compose/compose.yml" \
  -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" \
  -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" \
  config --quiet

if [[ ${CREATED_ENV} -eq 1 ]]; then
  rm -f "${SCRIPT_DIR}/deploy/compose/.env"
fi

rm -f "${TMP_ENV}"

echo "PASS: QEMU arm64 container execution and topology render verified successfully."
