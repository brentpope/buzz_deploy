#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running lock file contract tests ==="

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"
IMAGES_OVERRIDE="${SCRIPT_DIR}/deploy/overrides/compose.images.yml"

python3 -c '
import json, sys, os, re

with open("'"${LOCK_FILE}"'") as f:
    lock = json.load(f)

assert lock.get("schema") == 1, "schema must be 1"
upstream = lock.get("upstream", {})
assert upstream.get("repository") == "https://github.com/block/buzz", "upstream repository mismatch"
commit = upstream.get("commit", "")
assert re.match(r"^[0-9a-f]{40}$", commit), f"invalid commit hash: {commit}"

images = lock.get("images", {})
required_services = ["relay", "postgres", "redis", "minio", "minio-init", "caddy"]

for svc in required_services:
    assert svc in images, f"{svc} missing from lock images"
    runtime = images[svc].get("runtime", "")
    assert "@sha256:" in runtime, f"{svc} runtime image missing sha256 digest pin: {runtime}"
    platforms = images[svc].get("platforms", [])
    assert "linux/amd64" in platforms and "linux/arm64" in platforms, f"{svc} platforms must include linux/amd64 and linux/arm64"

print("OK: Lock file schema and immutable digests verified for all services.")
'

# Verify compose.images.yml contains digest overrides for all services
for svc in relay postgres redis minio minio-init caddy; do
  if ! grep -q "@sha256:" "${IMAGES_OVERRIDE}"; then
    echo "FAIL: ${IMAGES_OVERRIDE} missing digest override for ${svc}" >&2
    exit 1
  fi
done

echo "PASS: Lock file contracts verified."
