#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running lock file contract tests ==="

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"
IMAGES_OVERRIDE="${SCRIPT_DIR}/deploy/overrides/compose.images.yml"
CADDY_IMAGES_OVERRIDE="${SCRIPT_DIR}/deploy/overrides/compose.caddy.images.yml"

python3 -c '
import json, sys, os, re

with open("'"${LOCK_FILE}"'") as f:
    lock = json.load(f)

assert lock.get("schema") == 2, "schema must be 2"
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

utilities = lock.get("utilities", {})
expected_utility_capabilities = {
    "filesystem": {"sh", "tar", "sha256sum", "mkdir", "cp", "rm", "install", "chown", "chmod", "preserve_ownership_mode"},
    "minio_client": {"sh", "mc"},
}
for ut_key, expected_capabilities in expected_utility_capabilities.items():
    assert ut_key in utilities, f"utility {ut_key} missing from lock utilities"
    runtime = utilities[ut_key].get("runtime", "")
    assert "@sha256:" in runtime, f"{ut_key} runtime missing digest: {runtime}"
    platforms = utilities[ut_key].get("platforms", [])
    assert "linux/amd64" in platforms and "linux/arm64" in platforms
    capabilities = utilities[ut_key].get("capabilities", [])
    assert len(capabilities) == len(expected_capabilities) and set(capabilities) == expected_capabilities, f"{ut_key} capability set is not exact: {capabilities}"

print("OK: Lock file schema, Compose services, and utility digest pins verified.")
'

for svc in relay postgres redis minio minio-init; do
  if ! grep -q "@sha256:" "${IMAGES_OVERRIDE}"; then
    echo "FAIL: ${IMAGES_OVERRIDE} missing digest override for ${svc}" >&2
    exit 1
  fi
done

if grep -q "helper:" "${IMAGES_OVERRIDE}" || grep -q "caddy:" "${IMAGES_OVERRIDE}"; then
  echo "FAIL: ${IMAGES_OVERRIDE} must not define helper or caddy" >&2
  exit 1
fi

if ! grep -q "@sha256:" "${CADDY_IMAGES_OVERRIDE}"; then
  echo "FAIL: ${CADDY_IMAGES_OVERRIDE} missing digest override for caddy" >&2
  exit 1
fi

echo "PASS: Lock file contracts verified."
