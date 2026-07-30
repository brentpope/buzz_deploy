#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running lock file contract tests ==="

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"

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
assert "relay" in images, "relay missing from lock images"
relay_runtime = images["relay"].get("runtime", "")
assert re.match(r"^ghcr\.io/block/buzz@sha256:[0-9a-f]{64}$", relay_runtime), f"invalid relay runtime digest: {relay_runtime}"

platforms = images["relay"].get("platforms", [])
assert "linux/amd64" in platforms and "linux/arm64" in platforms, "platforms must include linux/amd64 and linux/arm64"
print("OK: Lock file schema and immutable digests verified.")
'

echo "PASS: Lock file contracts verified."
