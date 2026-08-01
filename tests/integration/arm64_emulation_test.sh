#!/usr/bin/env bash
# tests/integration/arm64_emulation_test.sh - Docker Integration Test: QEMU / arm64 Execution Gate

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"
source "${SCRIPT_DIR}/tests/integration/isolated_docker_daemon.sh"

echo "=== Running Docker Integration: QEMU / arm64 Runtime Container Gate ==="

if ! command -v docker >/dev/null 2>&1; then
  echo "FAIL: Docker executable not found on host." >&2
  exit 3
fi

export BUZZ_DOCKER_PLATFORM=linux/arm64
export DOCKER_DEFAULT_PLATFORM=linux/arm64
DISPOSABLE_PROJECT="buzz-disp-arm64-$(date +%s)_${RANDOM}"
export DISPOSABLE_PROJECT
TMP_ENV=""
CLEANUP_COMPLETE=0

cleanup_arm64() {
  local original_status=$?
  local cleanup_status=0
  trap - EXIT INT TERM
  if [[ ${CLEANUP_COMPLETE} -eq 0 ]]; then
    if [[ -n "${TMP_ENV:-}" && -e "${TMP_ENV}" ]]; then
      rm -f -- "${TMP_ENV}" || cleanup_status=1
    fi
    if [[ ${ISOLATED_DOCKERD_READY:-0} -eq 1 ]]; then
      assert_no_exact_project_resources "${DISPOSABLE_PROJECT}" || cleanup_status=1
    fi
    cleanup_isolated_docker_daemon || cleanup_status=1
  fi
  if [[ ${original_status} -ne 0 ]]; then
    exit "${original_status}"
  fi
  exit "${cleanup_status}"
}
trap cleanup_arm64 EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

start_isolated_docker_daemon

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"

# 1. Verify arm64 manifest & run arm64 probes for all locked images
python3 - "${LOCK_FILE}" << 'EOF'
import json, subprocess, sys, os

env = os.environ.copy()
env["DOCKER_DEFAULT_PLATFORM"] = "linux/arm64"
env["BUZZ_DOCKER_PLATFORM"] = "linux/arm64"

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
        uid = str(os.getuid())
        gid = str(os.getgid())
        cmd = [
            "docker", "run", "--rm", "--entrypoint", "/bin/sh",
            "--platform", "linux/arm64", "--user", f"{uid}:{gid}",
            "--read-only", "--security-opt", "no-new-privileges:true",
            "--cap-drop", "ALL", "--network", "none",
            "--tmpfs", f"/mc-config:rw,noexec,nosuid,nodev,size=8m,mode=0700,uid={uid},gid={gid}",
            "-e", "MC_CONFIG_DIR=/mc-config", rt,
            "-c", 'mc --version && test -w "${MC_CONFIG_DIR}"',
        ]
    elif name == "filesystem":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "uname", "-m"]
    elif name == "minio":
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "minio", "--version"]
    else:
        cmd = ["docker", "run", "--rm", "--platform", "linux/arm64", rt, "echo", "arm64_ok"]

    cmd[2:2] = [
        "--label", "com.docker.compose.project=" + os.environ["DISPOSABLE_PROJECT"],
        "--label", "com.buzz.test.disposable=true",
    ]

    res = subprocess.run(cmd, capture_output=True, text=True, env=env)
    if res.returncode != 0:
        print(f"FAIL: arm64 probe failed for {name}: {res.stderr}")
        sys.exit(1)

print("OK: All locked runtime & utility images executed under arm64 QEMU successfully.")
EOF

# 2. Render arm64 Compose topology without resolving the service-level .env.
# `config` creates no Docker resources, so no Compose `down` operation is needed.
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

DOCKER_DEFAULT_PLATFORM=linux/arm64 BUZZ_DOCKER_PLATFORM=linux/arm64 docker compose -p "${DISPOSABLE_PROJECT}" --env-file "${TMP_ENV}" \
  -f "${SCRIPT_DIR}/deploy/compose/compose.yml" \
  -f "${SCRIPT_DIR}/deploy/overrides/compose.images.yml" \
  -f "${SCRIPT_DIR}/deploy/overrides/compose.local.yml" \
  config --no-env-resolution --quiet

rm -f -- "${TMP_ENV}"
assert_no_exact_project_resources "${DISPOSABLE_PROJECT}"
assert_shared_docker_images_unchanged
cleanup_isolated_docker_daemon
CLEANUP_COMPLETE=1

echo "PASS: QEMU arm64 container execution probes and topology render verified (gate check only; full stack execution tested on native platform)."
