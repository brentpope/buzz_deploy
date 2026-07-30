#!/usr/bin/env bash
# tests/integration/arm64_emulation_test.sh - Docker Integration Test: QEMU / arm64 Execution Gate

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: QEMU / arm64 Runtime Container Gate ==="

if ! command -v docker >/dev/null 2>&1; then
  echo "[SKIP] Docker executable not found on host." >&2
  exit 3
fi

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"

# Extract arm64 pinned image digest from lock file
ARM64_IMAGE="$(python3 -c '
import json
with open("'"${LOCK_FILE}"'") as f:
    data = json.load(f)
print(data["images"]["redis"]["runtime"])
')"

echo "Running arm64 image under QEMU emulation: ${ARM64_IMAGE}..."
docker run --rm --platform linux/arm64 "${ARM64_IMAGE}" redis-cli --version

echo "PASS: QEMU arm64 container execution verified successfully."
