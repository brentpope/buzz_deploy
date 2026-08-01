#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running init module unit tests ==="

setup_test_env

FAKE_REPO="${TEST_TMPDIR}/repo"
mkdir -p "${FAKE_REPO}/deploy/compose" "${FAKE_REPO}/lib/buzz-deploy" "${FAKE_REPO}/deploy/overrides"
cp -r "${SCRIPT_DIR}/lib/buzz-deploy/"* "${FAKE_REPO}/lib/buzz-deploy/"
cp -r "${SCRIPT_DIR}/deploy/"* "${FAKE_REPO}/deploy/"
cp "${SCRIPT_DIR}/buzz-deploy" "${FAKE_REPO}/buzz-deploy"
chmod +x "${FAKE_REPO}/buzz-deploy" "${FAKE_REPO}/lib/buzz-deploy/"*.sh

VALID_PUBKEY="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

# 1. Non-interactive init in local mode
(
  cd "${FAKE_REPO}"
  ./buzz-deploy init --non-interactive --mode local --owner-pubkey "${VALID_PUBKEY}" --http-port 3000
)

ENV_FILE="${FAKE_REPO}/deploy/compose/.env"
if [[ ! -f "${ENV_FILE}" ]]; then
  echo "FAIL: Expected .env file not created" >&2
  exit 1
fi

# Check permissions
MODE="$(stat -c "%a" "${ENV_FILE}" 2>/dev/null || stat -f "%Lp" "${ENV_FILE}")"
assert_equals "600" "${MODE}" ".env file permissions must be 0600"

# Verify BUZZ_AUTO_MIGRATE=true on fresh init
if ! grep -q "BUZZ_AUTO_MIGRATE=true" "${ENV_FILE}"; then
  echo "FAIL: BUZZ_AUTO_MIGRATE=true expected on fresh init" >&2
  exit 1
fi

# Verify derived values in .env
if ! grep -q "EXPOSURE_MODE=local" "${ENV_FILE}"; then
  echo "FAIL: EXPOSURE_MODE=local expected in .env" >&2
  exit 1
fi

if ! grep -q "RELAY_URL=ws://127.0.0.1:3000" "${ENV_FILE}"; then
  echo "FAIL: RELAY_URL=ws://127.0.0.1:3000 expected in .env" >&2
  exit 1
fi

# 2. Re-running init without --reconfigure must be refused (exit code 4)
assert_status 4 bash -c "cd ${FAKE_REPO} && REPO_ROOT=${FAKE_REPO} ./buzz-deploy init --non-interactive --mode local --owner-pubkey ${VALID_PUBKEY}"

# 3. Test reconfigure preserves existing non-secret options
setup_mock_docker
(
  cd "${FAKE_REPO}"
  ./buzz-deploy up
)
(
  cd "${FAKE_REPO}"
  ./buzz-deploy reconfigure --non-interactive --owner-pubkey "${VALID_PUBKEY}"
)
if ! grep -q 'up -d --wait --force-recreate --remove-orphans' "${TEST_TMPDIR}/bin/mutations"; then
  echo "FAIL: Reconfigure committed config without reconciling the live topology" >&2
  exit 1
fi
if [[ -e "${FAKE_REPO}/.buzz-deploy/reconfigure-in-progress.json" ]]; then
  echo "FAIL: Successful reconfigure left an incomplete transition journal" >&2
  exit 1
fi
if ! grep -q "BUZZ_HTTP_PORT=3000" "${ENV_FILE}"; then
  echo "FAIL: reconfigure failed to preserve existing BUZZ_HTTP_PORT" >&2
  exit 1
fi

# 4. Option missing value under set -u must exit with status 2
assert_status 2 bash -c "cd ${FAKE_REPO} && REPO_ROOT=${FAKE_REPO} ./buzz-deploy init --non-interactive --owner-pubkey"

# 5. Public TLS mode without --accept-public-exposure must fail (exit code 4)
FAKE_REPO2="${TEST_TMPDIR}/repo2"
cp -r "${FAKE_REPO}" "${FAKE_REPO2}"
rm -f -- "${FAKE_REPO2}/deploy/compose/.env"
rm -rf -- "${FAKE_REPO2}/.buzz-deploy"
mkdir -p "${FAKE_REPO2}/.buzz-deploy"
chmod 0700 "${FAKE_REPO2}/.buzz-deploy"

assert_status 4 bash -c "cd ${FAKE_REPO2} && REPO_ROOT=${FAKE_REPO2} ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey ${VALID_PUBKEY} --domain buzz.example.com"

# 6. Public TLS mode with invalid IP domain must fail (exit code 2)
assert_status 2 bash -c "cd ${FAKE_REPO2} && REPO_ROOT=${FAKE_REPO2} ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey ${VALID_PUBKEY} --domain 127.0.0.1 --accept-public-exposure"

# 7. Public TLS mode with valid domain and explicit acceptance succeeds
(
  cd "${FAKE_REPO2}"
  REPO_ROOT="${FAKE_REPO2}" ./buzz-deploy init --non-interactive --mode public-tls --owner-pubkey "${VALID_PUBKEY}" --domain buzz.example.com --accept-public-exposure
)

ENV_FILE2="${FAKE_REPO2}/deploy/compose/.env"
if ! grep -q "EXPOSURE_MODE=public-tls" "${ENV_FILE2}"; then
  echo "FAIL: EXPOSURE_MODE=public-tls expected in .env" >&2
  exit 1
fi

if ! grep -q "RELAY_URL=wss://buzz.example.com" "${ENV_FILE2}"; then
  echo "FAIL: RELAY_URL=wss://buzz.example.com expected in .env" >&2
  exit 1
fi

# 8. Leaving public exposure is an explicit topology transition because it
# removes Caddy and changes host bindings.
(
  cd "${FAKE_REPO2}"
  ./buzz-deploy up
)
assert_status 4 bash -c "cd ${FAKE_REPO2} && ./buzz-deploy reconfigure --non-interactive --mode local --owner-pubkey ${VALID_PUBKEY}"
(
  cd "${FAKE_REPO2}"
  ./buzz-deploy reconfigure --non-interactive --mode local \
    --owner-pubkey "${VALID_PUBKEY}" --confirm-local-transition
)
if [[ -e "${FAKE_REPO2}/.buzz-deploy/reconfigure-in-progress.json" ]]; then
  echo "FAIL: Successful public-to-local reconfigure left a transition journal" >&2
  exit 1
fi

# 9. Non-interactive init with --generate-owner-key succeeds
FAKE_REPO3="${TEST_TMPDIR}/repo3"
cp -r "${FAKE_REPO}" "${FAKE_REPO3}"
rm -f -- "${FAKE_REPO3}/deploy/compose/.env"
rm -rf -- "${FAKE_REPO3}/.buzz-deploy"
mkdir -p "${FAKE_REPO3}/.buzz-deploy"
chmod 0700 "${FAKE_REPO3}/.buzz-deploy"

OUTPUT="$(cd "${FAKE_REPO3}" && REPO_ROOT="${FAKE_REPO3}" ./buzz-deploy init --non-interactive --mode local --generate-owner-key --http-port 3000 2>/dev/null)"
echo "${OUTPUT}" | head -1 > /dev/null
# stdout must contain the public key and recovery file path
PUBKEY_LINE="$(echo "${OUTPUT}" | sed -n '1p')"
RECOVERY_LINE="$(echo "${OUTPUT}" | sed -n '2p')"
assert_contains "${RECOVERY_LINE}" "Owner key recovery file"

# owner-key.hex must exist with 0600 permissions
OWNER_KEY_FILE="${FAKE_REPO3}/.buzz-deploy/owner-key.hex"
if [[ ! -f "${OWNER_KEY_FILE}" ]]; then
  echo "FAIL: owner-key.hex not created" >&2
  exit 1
fi
OWNER_KEY_MODE="$(stat -c "%a" "${OWNER_KEY_FILE}" 2>/dev/null || stat -f "%Lp" "${OWNER_KEY_FILE}")"
assert_equals "600" "${OWNER_KEY_MODE}" "owner-key.hex permissions must be 0600"

# owner-key.hex content must be valid 64-hex private key
OWNER_KEY_CONTENT="$(cat "${OWNER_KEY_FILE}")"
if [[ "${#OWNER_KEY_CONTENT}" -ne 64 ]]; then
  echo "FAIL: owner-key.hex content must be exactly 64 hex characters (got ${#OWNER_KEY_CONTENT})" >&2
  exit 1
fi
if ! [[ "${OWNER_KEY_CONTENT}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "FAIL: owner-key.hex content is not a valid 64-char hex string" >&2
  exit 1
fi

# Private key must NOT appear in .env
if grep -qF "${OWNER_KEY_CONTENT}" "${FAKE_REPO3}/deploy/compose/.env"; then
  echo "FAIL: Private key leaked into .env" >&2
  exit 1
fi

# Private key must NOT appear in init stdout
if [[ "${OUTPUT}" == *"${OWNER_KEY_CONTENT}"* ]]; then
  echo "FAIL: Private key leaked into init stdout" >&2
  exit 1
fi

# Generated public key in .env must match stdout pubkey
ENV_PUBKEY="$(grep "^RELAY_OWNER_PUBKEY=" "${FAKE_REPO3}/deploy/compose/.env" | cut -d= -f2)"
assert_equals "${PUBKEY_LINE}" "${ENV_PUBKEY}" "RELAY_OWNER_PUBKEY in .env must match generated public key"

# 10. Both --owner-pubkey and --generate-owner-key must exit with status 2
assert_status 2 bash -c "cd ${FAKE_REPO3} && REPO_ROOT=${FAKE_REPO3} ./buzz-deploy init --non-interactive --mode local --owner-pubkey ${VALID_PUBKEY} --generate-owner-key"

# 11. Neither --owner-pubkey nor --generate-owner-key in non-interactive mode must exit with status 2
FAKE_REPO4="${TEST_TMPDIR}/repo4"
cp -r "${FAKE_REPO}" "${FAKE_REPO4}"
rm -f -- "${FAKE_REPO4}/deploy/compose/.env"
rm -rf -- "${FAKE_REPO4}/.buzz-deploy"
mkdir -p "${FAKE_REPO4}/.buzz-deploy"
chmod 0700 "${FAKE_REPO4}/.buzz-deploy"
assert_status 2 bash -c "cd ${FAKE_REPO4} && REPO_ROOT=${FAKE_REPO4} ./buzz-deploy init --non-interactive --mode local"

# 12. Re-running generate must fail if owner-key.hex already exists
assert_status 4 bash -c "cd ${FAKE_REPO3} && REPO_ROOT=${FAKE_REPO3} ./buzz-deploy init --non-interactive --generate-owner-key"

teardown_test_env

echo "PASS: Init module unit tests verified."
