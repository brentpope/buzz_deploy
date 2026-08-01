#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running local restore plan unit tests ==="

setup_test_env
FAKE_REPO="${TEST_TMPDIR}/repo"
VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)

LOCAL_PLAN="${TEST_TMPDIR}/local-plan.json"
python3 "${FAKE_REPO}/lib/buzz-deploy/restore_plan.py" build \
  --project buzz-prod \
  --mode local \
  --config "${FAKE_REPO}/deploy/compose/.env" \
  --state-dir "${FAKE_REPO}/.buzz-deploy" \
  --expected-lock "${FAKE_REPO}/deploy/upstream.lock.json" \
  --output "${LOCAL_PLAN}"

python3 - "${LOCAL_PLAN}" <<'EOF'
import json, sys
with open(sys.argv[1]) as f:
    plan = json.load(f)
assert plan["schema"] == "buzz-deploy-restore-plan/v1"
assert plan["project_name"] == "buzz-prod"
assert plan["exposure_mode"] == "local"
assert plan["public_exposure_consent"] is False
assert plan["volumes_to_recreate"] == [
    "buzz-prod_buzz-postgres-data",
    "buzz-prod_buzz-redis-data",
    "buzz-prod_buzz-minio-data",
    "buzz-prod_buzz-git-data",
]
serialized = json.dumps(plan)
for secret_name in ("POSTGRES_PASSWORD", "REDIS_PASSWORD", "BUZZ_S3_SECRET_KEY"):
    assert secret_name not in serialized
EOF

ARCHIVE_EVIDENCE="${TEST_TMPDIR}/archive-evidence.json"
python3 - "${LOCAL_PLAN}" "${ARCHIVE_EVIDENCE}" <<'EOF'
import json, sys
with open(sys.argv[1]) as source:
    plan = json.load(source)
evidence = {
    "protocol": "buzz-deploy-backup/v2",
    "project_name": plan["project_name"],
    "exposure_mode": plan["exposure_mode"],
    "deployment_id": plan["expected_deployment_id"],
    "source_lock_sha256": plan["expected_lock_sha256"],
    "stores": plan["store_parameters"],
    "components": [],
    "staging_dir": "/immutable/test-stage",
}
evidence["stores"]["minio"]["bucket"] = "attacker-selected-bucket"
with open(sys.argv[2], "w") as output:
    json.dump(evidence, output)
EOF

if python3 "${FAKE_REPO}/lib/buzz-deploy/restore_plan.py" validate-compatibility \
  --plan "${LOCAL_PLAN}" \
  --archive-evidence "${ARCHIVE_EVIDENCE}" \
  --current-config "${FAKE_REPO}/deploy/compose/.env" >/dev/null 2>&1; then
  echo "FAIL: Archive store parameters incompatible with the local RestorePlan were accepted" >&2
  exit 1
fi

python3 - "${FAKE_REPO}/lib/buzz-deploy/restore.sh" <<'EOF'
import sys
source = open(sys.argv[1], encoding="utf-8").read()
barrier = source.split('log_info "Archive preflight validation passed completely.', 1)[0]
if barrier.count('validate_restore_compose_config ') < 2:
    raise SystemExit("FAIL: Restore does not render both archive evidence and local target Compose before mutation")
EOF

if python3 "${FAKE_REPO}/lib/buzz-deploy/restore_plan.py" build \
  --project buzz-prod --mode attacker-mode \
  --config "${FAKE_REPO}/deploy/compose/.env" \
  --state-dir "${FAKE_REPO}/.buzz-deploy" \
  --expected-lock "${FAKE_REPO}/deploy/upstream.lock.json" \
  --output "${TEST_TMPDIR}/attacker-plan.json" >/dev/null 2>&1; then
  echo "FAIL: Unsupported local restore mode was accepted" >&2
  exit 1
fi

PUBLIC_REPO="${TEST_TMPDIR}/public-repo"
cp -r "${FAKE_REPO}" "${PUBLIC_REPO}"
rm -f "${PUBLIC_REPO}/deploy/compose/.env" "${PUBLIC_REPO}/.buzz-deploy/state.env"
(
  cd "${PUBLIC_REPO}"
  env -u REPO_ROOT -u STATE_DIR -u LOCK_FILE \
    ./buzz-deploy init --non-interactive --mode public-tls \
    --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com \
    --accept-public-exposure
)

if python3 "${PUBLIC_REPO}/lib/buzz-deploy/restore_plan.py" build \
  --project buzz-prod --mode public-tls \
  --config "${PUBLIC_REPO}/deploy/compose/.env" \
  --state-dir "${PUBLIC_REPO}/.buzz-deploy" \
  --expected-lock "${PUBLIC_REPO}/deploy/upstream.lock.json" \
  --output "${TEST_TMPDIR}/public-plan.json" >/dev/null 2>&1; then
  echo "FAIL: Public restore plan succeeded without operation-local consent" >&2
  exit 1
fi

python3 "${PUBLIC_REPO}/lib/buzz-deploy/restore_plan.py" build \
  --project buzz-prod --mode public-tls --allow-public-exposure \
  --config "${PUBLIC_REPO}/deploy/compose/.env" \
  --state-dir "${PUBLIC_REPO}/.buzz-deploy" \
  --expected-lock "${PUBLIC_REPO}/deploy/upstream.lock.json" \
  --output "${TEST_TMPDIR}/public-plan.json"

teardown_test_env
echo "PASS: Local restore plan unit tests passed."
