#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
# shellcheck source=tests/test-helper.sh
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running Nostr owner keypair unit tests ==="

assert_matches() {
  local pattern="$1"
  local value="$2"
  local msg="${3:-Value does not match pattern}"
  if [[ ! "${value}" =~ ${pattern} ]]; then
    echo "FAIL: ${msg}" >&2
    echo "  Pattern: '${pattern}'" >&2
    exit 1
  fi
}

assert_not_equals() {
  local unexpected="$1"
  local actual="$2"
  local msg="${3:-Values should differ}"
  if [[ "${unexpected}" == "${actual}" ]]; then
    echo "FAIL: ${msg}" >&2
    exit 1
  fi
}

# Test 1: generated keypair has correct format and values differ
pair="$(generate_nostr_owner_keypair)"
private_key="${pair%%:*}"
public_key="${pair##*:}"

assert_matches '^[0-9a-f]{64}$' "$private_key" "Private key must be 64 lowercase hex chars"
assert_matches '^[0-9a-f]{64}$' "$public_key" "Public key must be 64 lowercase hex chars"
assert_not_equals "$private_key" "$public_key" "Private and public keys must differ"

# Test 2: repeated generation produces valid pairs
pair2="$(generate_nostr_owner_keypair)"
private_key2="${pair2%%:*}"
public_key2="${pair2##*:}"
assert_matches '^[0-9a-f]{64}$' "$private_key2" "Second private key must be 64 lowercase hex chars"
assert_matches '^[0-9a-f]{64}$' "$public_key2" "Second public key must be 64 lowercase hex chars"

# Test 3: no private key material is logged to stderr on success
stderr_output="$(generate_nostr_owner_keypair 2>&1 >/dev/null)" || true
if [[ -n "${stderr_output}" ]]; then
  echo "FAIL: generate_nostr_owner_keypair produced unexpected stderr output" >&2
  echo "  stderr length: ${#stderr_output} byte(s)" >&2
  exit 1
fi

# Test 4: malformed OpenSSL output causes failure
mock_dir="$(mktemp -d)"
cleanup_mock() { rm -rf "${mock_dir}"; }
trap cleanup_mock EXIT

cat > "${mock_dir}/openssl" << 'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *"ec -in"*"-text"* ]]; then
  echo "garbage non-key output"
  exit 0
fi
exec /usr/bin/openssl "$@"
MOCK
chmod +x "${mock_dir}/openssl"

malformed_status=0
(
  PATH="${mock_dir}:${PATH}" generate_nostr_owner_keypair >/dev/null 2>&1
) || malformed_status=$?

if [[ ${malformed_status} -ne 4 ]]; then
  echo "FAIL: Malformed OpenSSL output should exit with status 4, got ${malformed_status}" >&2
  exit 1
fi

echo "PASS: Nostr owner keypair unit tests passed."