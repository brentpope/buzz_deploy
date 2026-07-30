#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running upstream bundle contract tests ==="

# 1. Assert no root compose file exists in repo (forbidden development infrastructure)
if [[ -f "${SCRIPT_DIR}/docker-compose.yml" || -f "${SCRIPT_DIR}/compose.yml" ]]; then
  echo "FAIL: Root docker-compose.yml or compose.yml must not exist in wrapper root" >&2
  exit 1
fi

# 2. Assert all vendored files exist in deploy/compose/
REQUIRED_FILES=(
  "deploy/compose/compose.yml"
  "deploy/compose/compose.caddy.yml"
  "deploy/compose/.env.example"
  "deploy/compose/Caddyfile"
  "deploy/compose/README.upstream.md"
  "deploy/compose/run.upstream.sh"
)

for file in "${REQUIRED_FILES[@]}"; do
  if [[ ! -f "${SCRIPT_DIR}/${file}" ]]; then
    echo "FAIL: Required vendored file missing: ${file}" >&2
    exit 1
  fi
done

# 3. Assert run.upstream.sh is non-executable
if [[ -x "${SCRIPT_DIR}/deploy/compose/run.upstream.sh" ]]; then
  echo "FAIL: run.upstream.sh must be non-executable" >&2
  exit 1
fi

# 4. Verify sha256 checksums match deploy/upstream.lock.json entries
LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"
if [[ ! -f "${LOCK_FILE}" ]]; then
  echo "FAIL: Lock file deploy/upstream.lock.json missing" >&2
  exit 1
fi

# Parse files array from lock file using basic grep/awk/jq if available or standard python/grep
python3 -c '
import json, hashlib, sys, os

repo_dir = "'"${SCRIPT_DIR}"'"
with open(os.path.join(repo_dir, "deploy/upstream.lock.json")) as f:
    lock = json.load(f)

for item in lock["files"]:
    dest = item["destination"]
    expected_hash = item["sha256"]
    filepath = os.path.join(repo_dir, dest)
    if not os.path.exists(filepath):
        print(f"FAIL: File listed in lock missing: {dest}")
        sys.exit(1)
    with open(filepath, "rb") as gf:
        actual_hash = hashlib.sha256(gf.read()).hexdigest()
    if actual_hash != expected_hash:
        print(f"FAIL: Hash mismatch for {dest}: expected {expected_hash}, got {actual_hash}")
        sys.exit(1)
print("OK: All vendored file hashes match deploy/upstream.lock.json")
'

echo "PASS: Upstream bundle contracts verified."
