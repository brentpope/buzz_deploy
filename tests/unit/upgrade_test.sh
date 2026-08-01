#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running upgrade module unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
OUT_DIR="${TEST_TMPDIR}/backups"
mkdir -p "${FAKE_REPO}" "${OUT_DIR}"

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
)

# 1. Upgrade plan without active lock must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && ./buzz-deploy upgrade plan"

# 2. Record initial active lock (simulating first successful 'up')
setup_mock_docker
(
  cd "${FAKE_REPO}"
  ./buzz-deploy up
)

ACTIVE_LOCK="${FAKE_REPO}/.buzz-deploy/active-lock.json"
if [[ ! -f "${ACTIVE_LOCK}" ]]; then
  echo "FAIL: Active lock file missing after initial up" >&2
  exit 1
fi
if [[ ! -f "${FAKE_REPO}/.buzz-deploy/active-bundle/compose/compose.yml" || \
      ! -f "${FAKE_REPO}/.buzz-deploy/active-bundle/compose/.env" ]]; then
  echo "FAIL: Initial activation did not preserve an immutable runtime bundle for A recovery" >&2
  exit 1
fi

# 3. Test upgrade plan output with active lock
out="$(cd "${FAKE_REPO}" && ./buzz-deploy upgrade plan)"
assert_contains "${out}" "Active upstream commit: c9aa55505c544c608ff71648bbfd21b235637f19" "Plan outputs active commit"
assert_contains "${out}" "Target upstream commit: c9aa55505c544c608ff71648bbfd21b235637f19" "Plan outputs target commit"

# 4. Test upgrade apply without --backup-dir fails with exit code 2
assert_status 2 bash -c "cd ${FAKE_REPO} && ./buzz-deploy upgrade apply"

# 5. Applying an identical lock is a no-op and preserves the active lock.
(
  cd "${FAKE_REPO}"
  ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}"
)

if [[ ! -f "${ACTIVE_LOCK}" ]]; then
  echo "FAIL: Active lock file missing after upgrade apply" >&2
  exit 1
fi

MODE="$(stat -c "%a" "${ACTIVE_LOCK}" 2>/dev/null || stat -f "%Lp" "${ACTIVE_LOCK}")"
assert_equals "600" "${MODE}" "Active lock file mode must be 0600"

# 6. A failed target B must produce and recover from an archive bound to active
# A, not the mutable repository target B.
ACTIVE_A_COPY="${TEST_TMPDIR}/active-a.json"
cp "${ACTIVE_LOCK}" "${ACTIVE_A_COPY}"
ACTIVE_A_SHA="$(sha256sum "${ACTIVE_A_COPY}" | awk '{print $1}')"

python3 - "${FAKE_REPO}/deploy/upstream.lock.json" <<'EOF'
import json, sys
path = sys.argv[1]
with open(path) as source:
    lock = json.load(source)
lock["upstream"]["commit"] = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
with open(path, "w") as output:
    json.dump(lock, output, indent=2)
    output.write("\n")
EOF

touch "${TEST_TMPDIR}/bin/fail-up-wait-once"
set +e
FAILED_UPGRADE_OUTPUT="$(cd "${FAKE_REPO}" && ./buzz-deploy upgrade apply --backup-dir "${OUT_DIR}" 2>&1)"
FAILED_UPGRADE_STATUS=$?
set -e
printf '%s\n' "${FAILED_UPGRADE_OUTPUT}"
assert_equals "4" "${FAILED_UPGRADE_STATUS}" "Failed B upgrade must exit unsafe-state status"

if ! grep -q 'restore-git' "${TEST_TMPDIR}/bin/mutations"; then
  echo "FAIL: Failed-B recovery marked A recovered without restoring the A-bound four-store archive" >&2
  exit 1
fi

FAILED_ARCHIVE="$(find "${OUT_DIR}" -maxdepth 1 -name 'buzz-backup-*.tar.gz' -print -quit)"
if [[ -z "${FAILED_ARCHIVE}" ]]; then
  echo "FAIL: Failed B upgrade did not preserve its pre-upgrade archive" >&2
  exit 1
fi

ARCHIVE_LOCK_SHA="$(python3 - "${FAILED_ARCHIVE}" <<'EOF'
import hashlib, sys, tarfile
with tarfile.open(sys.argv[1], "r:*") as archive:
    source = archive.extractfile("metadata/source-lock.json")
    assert source is not None
    print(hashlib.sha256(source.read()).hexdigest())
EOF
)"
assert_equals "${ACTIVE_A_SHA}" "${ARCHIVE_LOCK_SHA}" "Failed B archive must be bound to active A"

JOURNAL="${FAKE_REPO}/.buzz-deploy/upgrade-in-progress.json"
JOURNAL_PHASE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["phase"])' "${JOURNAL}")"
assert_equals "RECOVERED_ACTIVE" "${JOURNAL_PHASE}" "Failed B must record successful A recovery"

# The recovery archive must validate and restore while repository target B is
# still checked out; successful restore clears ambiguity and keeps A active.
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restore "${FAILED_ARCHIVE}" --confirm-project buzz-prod
)
cmp "${ACTIVE_A_COPY}" "${ACTIVE_LOCK}"

teardown_test_env

echo "PASS: Upgrade module unit tests verified."
