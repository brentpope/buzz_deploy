#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running restore module unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

# Set up mock docker to generate valid backup
setup_mock_docker

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
  ./buzz-deploy up
  ./buzz-deploy backup create --output "${OUT_DIR}"
)

ARCHIVE="$(ls -1 "${OUT_DIR}"/buzz-backup-*.tar.gz | head -n 1)"

# 1. Restore without project confirmation must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy restore ${ARCHIVE}"

# 2. Restore with wrong project confirmation must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy restore ${ARCHIVE} --confirm-project wrong-project"

# 3. Test untrusted archive member rejection (exit code 4)
BAD_ARCHIVE="${OUT_DIR}/bad-backup.tar.gz"
BAD_STAGE="${TEST_TMPDIR}/bad-stage"
mkdir -p "${BAD_STAGE}/deploy/compose"
cp "${FAKE_REPO}/deploy/compose/.env" "${BAD_STAGE}/.env"
echo '{"format_version":1}' > "${BAD_STAGE}/manifest.json"
echo "malicious content" > "${BAD_STAGE}/deploy/compose/malicious.sh"
(
  cd "${BAD_STAGE}"
  find . -type f | sort | xargs sha256sum > SHA256SUMS
  tar -czf "${BAD_ARCHIVE}" .
)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy restore ${BAD_ARCHIVE} --confirm-project buzz-prod"

# 4. Restore with correct project confirmation succeeds
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project buzz-prod
)

# 5. A destructive partial restore must have a supported, journal-bound resume
# path; operators must not need to edit protected state by hand.
PRIOR_STAGE="${FAKE_REPO}/.buzz-deploy/tmp/restore-stage-prior"
mkdir -p "${PRIOR_STAGE}"
printf '%s\n' '{}' > "${PRIOR_STAGE}/restore-plan.json"
python3 - "${FAKE_REPO}/.buzz-deploy/restore-in-progress.json" "${ARCHIVE}" "${PRIOR_STAGE}" "${FAKE_REPO}/.buzz-deploy/active-lock.json" <<'EOF'
import hashlib, json, sys
with open(sys.argv[4], "rb") as source:
    deployment_id = "sha256:" + hashlib.sha256(source.read()).hexdigest()
with open(sys.argv[1], "w") as output:
    json.dump({
        "schema": "buzz-deploy-restore-transaction/v1",
        "phase": "RECOVERY_REQUIRED",
        "archive_path": sys.argv[2],
        "staging_dir": sys.argv[3],
        "restore_plan": sys.argv[3] + "/restore-plan.json",
        "project_name": "buzz-prod",
        "exposure_mode": "local",
        "expected_deployment_id": deployment_id,
        "timestamp": "2026-08-01T00:00:00Z",
    }, output)
EOF
chmod 0600 "${FAKE_REPO}/.buzz-deploy/restore-in-progress.json"
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restore "${ARCHIVE}" --confirm-project buzz-prod --resume
)
[[ ! -e "${FAKE_REPO}/.buzz-deploy/restore-in-progress.json" ]] || {
  echo "FAIL: Successful restore resume left the incomplete restore journal" >&2
  exit 1
}
[[ ! -e "${PRIOR_STAGE}" ]] || {
  echo "FAIL: Successful restore resume left the prior preserved staging directory" >&2
  exit 1
}

teardown_test_env

echo "PASS: Restore module unit tests verified."
