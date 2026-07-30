#!/usr/bin/env bash
# tests/integration/upgrade_test.sh - Docker Integration Test: Supported Lock Transition & Upgrade Failure Recovery

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Docker Integration: Lock Transition & Failed Upgrade Recovery ==="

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

  # Active lock missing before first up
  assert_status 4 ./buzz-deploy upgrade plan

  # Initial up creates active lock matching repo lock
  ./buzz-deploy up
  ./buzz-deploy upgrade plan

  # 1. Simulate new upstream commit release in repository lock B
  NEW_COMMIT="e0bb66616d655d719ff82759ccce32c346748f20"
  python3 - "${NEW_COMMIT}" << 'EOF'
import json, hashlib, sys

new_commit = sys.argv[1]
with open("deploy/upstream.lock.json", "r+") as f:
    data = json.load(f)
    data["upstream"]["commit"] = new_commit
    f.seek(0)
    json.dump(data, f, indent=2)
    f.truncate()
EOF

  # Update compose.local.yml hash in lock file
  python3 -c '
import json, hashlib
with open("deploy/overrides/compose.local.yml", "rb") as f:
    h = hashlib.sha256(f.read()).hexdigest()
with open("deploy/upstream.lock.json", "r+") as f:
    d = json.load(f)
    for item in d.get("files", []):
        if item.get("destination") == "deploy/overrides/compose.local.yml":
            item["sha256"] = h
    f.seek(0)
    json.dump(d, f, indent=2)
    f.truncate()
'

  # 2. Ordinary 'up' MUST refuse divergent active lock B vs active lock A (exit code 4)
  assert_status 4 ./buzz-deploy up

  # 3. Upgrade plan detects valid transition
  ./buzz-deploy upgrade plan | grep -q "Upgrade available!"

  # 4. Upgrade apply successfully transitions active lock to B
  ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}"

  # Verify active lock was updated to new commit B
  ACTIVE_COMMIT="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"
  if [[ "${ACTIVE_COMMIT}" != "${NEW_COMMIT}" ]]; then
    echo "FAIL: Active lock commit '${ACTIVE_COMMIT}' did not match upgraded commit '${NEW_COMMIT}'" >&2
    exit 1
  fi

  # 5. Test failed-upgrade recovery: simulate container failure during upgrade to lock C
  FAIL_COMMIT="f0cc77727e766e820aa93860dddf43d457859a31"
  python3 - "${FAIL_COMMIT}" << 'EOF'
import json, sys

fail_commit = sys.argv[1]
with open("deploy/upstream.lock.json", "r+") as f:
    data = json.load(f)
    data["upstream"]["commit"] = fail_commit
    # Set unpullable image digest to force compose pull/up failure
    data["images"]["relay"]["runtime"] = "ghcr.io/block/buzz@sha256:0000000000000000000000000000000000000000000000000000000000000000"
    f.seek(0)
    json.dump(data, f, indent=2)
    f.truncate()
EOF

  # Update compose.images.yml to match broken pin
  sed -i 's|ghcr.io/block/buzz@sha256:.*|ghcr.io/block/buzz@sha256:0000000000000000000000000000000000000000000000000000000000000000|' deploy/overrides/compose.images.yml

  # Upgrade apply MUST fail (exit code 5)
  assert_status 5 ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}"

  # Verify active lock remains at B (not corrupted to broken C)
  STILL_ACTIVE="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"
  if [[ "${STILL_ACTIVE}" != "${NEW_COMMIT}" ]]; then
    echo "FAIL: Active lock was modified during failed upgrade! Expected '${NEW_COMMIT}', got '${STILL_ACTIVE}'" >&2
    exit 1
  fi

  ./buzz-deploy down
)

teardown_test_env

echo "PASS: Docker Integration Lock Transition & Upgrade Failure Recovery verified."
