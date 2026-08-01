#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running restore preflight non-mutation unit tests ==="

setup_test_env
setup_mock_docker
FAKE_REPO="${TEST_TMPDIR}/repo"
LOCAL_BACKUPS="${TEST_TMPDIR}/local-backups"
PUBLIC_BACKUPS="${TEST_TMPDIR}/public-backups"
MOCK_DIR="${TEST_TMPDIR}/bin"
MUTATION_LOG="${MOCK_DIR}/mutations"
VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
mkdir -p "${LOCAL_BACKUPS}" "${PUBLIC_BACKUPS}"

(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}"
  ./buzz-deploy up
  ./buzz-deploy backup create --output "${LOCAL_BACKUPS}"
)
LOCAL_ARCHIVE="$(find "${LOCAL_BACKUPS}" -maxdepth 1 -name 'buzz-backup-*.tar.gz' -print -quit)"

failures=0

# A Compose render failure must occur before down, volume removal, or a utility
# container. The baseline never attempts this render before mutation.
: > "${MUTATION_LOG}"
touch "${MOCK_DIR}/fail-config-quiet"
set +e
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restore "${LOCAL_ARCHIVE}" --confirm-project buzz-prod
) >"${TEST_TMPDIR}/compose-failure.out" 2>&1
compose_status=$?
set -e
rm -f "${MOCK_DIR}/fail-config-quiet"
if [[ ${compose_status} -ne 4 ]]; then
  echo "FAIL: Restore with invalid Compose render exited ${compose_status}, expected 4" >&2
  failures=$((failures + 1))
fi
if [[ -s "${MUTATION_LOG}" ]]; then
  echo "FAIL: Restore mutated Docker before rejecting invalid Compose render:" >&2
  sed 's/^/  /' "${MUTATION_LOG}" >&2
  failures=$((failures + 1))
fi

# Build a valid public archive under durable consent, then return the local
# installation to local mode. The archive must not be able to select public
# targets, and missing operation-local consent must cause zero Docker mutation.
(
  cd "${FAKE_REPO}"
  ./buzz-deploy reconfigure --non-interactive --mode public-tls \
    --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com \
    --accept-public-exposure
  ./buzz-deploy up
  ./buzz-deploy backup create --output "${PUBLIC_BACKUPS}"
  ./buzz-deploy reconfigure --non-interactive --mode local \
    --owner-pubkey "${VALID_PUBKEY}" --confirm-local-transition
)
PUBLIC_ARCHIVE="$(find "${PUBLIC_BACKUPS}" -maxdepth 1 -name 'buzz-backup-*.tar.gz' -print -quit)"

: > "${MUTATION_LOG}"
set +e
(
  cd "${FAKE_REPO}"
  ./buzz-deploy restore "${PUBLIC_ARCHIVE}" --confirm-project buzz-prod
) >"${TEST_TMPDIR}/consent-failure.out" 2>&1
consent_status=$?
set -e
if [[ ${consent_status} -ne 4 ]]; then
  echo "FAIL: Public archive without local consent exited ${consent_status}, expected 4" >&2
  failures=$((failures + 1))
fi
if [[ -s "${MUTATION_LOG}" ]]; then
  echo "FAIL: Public archive selected destructive Docker targets before local consent:" >&2
  sed 's/^/  /' "${MUTATION_LOG}" >&2
  failures=$((failures + 1))
fi

if [[ ${failures} -ne 0 ]]; then
  echo "FAIL: ${failures} restore preflight safety assertions failed" >&2
  exit 1
fi

teardown_test_env
echo "PASS: Restore preflight rejects unsafe plans with zero Docker mutation."
