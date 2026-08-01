#!/usr/bin/env bash
# tests/integration/upgrade_test.sh - Disposable Docker Integration Test: Upgrade Failure & Journal Drill

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/tests/integration/docker_test_helpers.sh"

echo "=== Running Disposable Docker Integration: Upgrade Failure Drill ==="

TEST_UUID="$(date +%s)_${RANDOM}"
DISPOSABLE_PROJECT="buzz-disp-upg-${TEST_UUID}"
HTTP_PORT=$(( 20000 + RANDOM % 10000 ))
TEST_WORKDIR="$(mktemp -d)"
OUT_DIR="$(mktemp -d)"
NATIVE_PLATFORM="$(get_docker_platform)"
CLEANUP_COMPLETE=0

cleanup_docker_resources() {
  local original_status=$?
  local cleanup_status=0
  trap - EXIT INT TERM
  if [[ ${CLEANUP_COMPLETE} -eq 0 ]]; then
    cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}" || cleanup_status=1
    rm -rf "${TEST_WORKDIR}" "${OUT_DIR}" || cleanup_status=1
  fi
  if [[ ${original_status} -ne 0 ]]; then
    exit "${original_status}"
  fi
  exit "${cleanup_status}"
}
trap cleanup_docker_resources EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cp -r "${SCRIPT_DIR}/lib" "${SCRIPT_DIR}/deploy" "${SCRIPT_DIR}/buzz-deploy" "${TEST_WORKDIR}/"
chmod +x "${TEST_WORKDIR}/buzz-deploy" "${TEST_WORKDIR}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

export BUZZ_TEST_MODE=1
export BUZZ_PROJECT_NAME="${DISPOSABLE_PROJECT}"

(
  cd "${TEST_WORKDIR}"

  log_info "1. Initializing and starting active deployment lock A..."
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port "${HTTP_PORT}"
  ./buzz-deploy up

  ACTIVE_COMMIT_A="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"

  log_info "2. Modifying target repository lock B to point to non-existent image digest..."
  python3 -c '
import json
with open("deploy/upstream.lock.json") as f:
    d = json.load(f)
d["upstream"]["commit"] = "ffffffffffffffffffffffffffffffffffffffff"
d["images"]["postgres"]["runtime"] = "postgres@sha256:0000000000000000000000000000000000000000000000000000000000000000"
with open("deploy/upstream.lock.json", "w") as f:
    json.dump(d, f, indent=2)
'

  # Update compose.images.yml to match modified lock
  python3 -c '
with open("deploy/overrides/compose.images.yml", "w") as f:
    f.write("""services:
  relay:
    image: ghcr.io/block/buzz@sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6
  postgres:
    image: postgres@sha256:0000000000000000000000000000000000000000000000000000000000000000
  redis:
    image: redis@sha256:e7723ff73d963f5cc6d9c4643ea3d989527a402a319239054e9472a7fb9219a2
  minio:
    image: minio/minio@sha256:14cea493d9a34af32f524e538b8346cf79f3321eff8e708c1e2960462bd8936e
  minio-init:
    image: minio/mc@sha256:a7fe349ef4bd8521fb8497f55c6042871b2ae640607cf99d9bede5e9bdf11727
""")
'

  # Re-calculate hash in lock file for compose.images.yml and files
  python3 -c '
import json, hashlib
with open("deploy/upstream.lock.json") as f:
    d = json.load(f)
for entry in d["files"]:
    with open(entry["destination"], "rb") as fp:
        entry["sha256"] = hashlib.sha256(fp.read()).hexdigest()
with open("deploy/upstream.lock.json", "w") as f:
    json.dump(d, f, indent=2)
'

  log_info "3. Executing upgrade apply (expecting target pull/readiness failure)..."
  set +e
  UPG_OUTPUT="$(./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}" 2>&1)"
  UPG_RES=$?
  set -e
  printf '%s\n' "${UPG_OUTPUT}"

  if [[ ${UPG_RES} -eq 0 ]]; then
    die 4 "Upgrade apply should have failed for invalid target image"
  fi

  log_info "4. Verifying pre-upgrade backup archive exists and is verified..."
  ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz 2>/dev/null | head -n 1)"
  if [[ -z "${ARCHIVE}" || ! -f "${ARCHIVE}" ]]; then
    die 4 "Pre-upgrade backup archive was not produced!"
  fi
  ./buzz-deploy backup verify "${ARCHIVE}"

  log_info "5. Verifying active lock remains A and upgrade journal exists..."
  ACTIVE_COMMIT_AFTER="$(python3 -c 'import json; print(json.load(open(".buzz-deploy/active-lock.json"))["upstream"]["commit"])')"
  if [[ "${ACTIVE_COMMIT_AFTER}" != "${ACTIVE_COMMIT_A}" ]]; then
    die 4 "Active lock was improperly mutated on failed upgrade! Got ${ACTIVE_COMMIT_AFTER}, expected ${ACTIVE_COMMIT_A}"
  fi

  if [[ ! -f ".buzz-deploy/upgrade-in-progress.json" ]]; then
    die 4 "Upgrade journal .buzz-deploy/upgrade-in-progress.json missing after failed upgrade!"
  fi

  log_info "6. Verifying ordinary 'up' refuses while upgrade journal exists..."
  set +e
  ./buzz-deploy up 2>/dev/null
  UP_RES=$?
  set -e

  if [[ ${UP_RES} -eq 0 ]]; then
    die 4 "Ordinary 'up' should have been refused while upgrade journal exists"
  fi

  ./buzz-deploy down
)

cleanup_disposable_docker_project "${DISPOSABLE_PROJECT}" "${TEST_WORKDIR}" "${NATIVE_PLATFORM}"
rm -rf "${TEST_WORKDIR}" "${OUT_DIR}"
CLEANUP_COMPLETE=1

echo "PASS: Disposable Docker Integration Upgrade Failure Drill verified."
