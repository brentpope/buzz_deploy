#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/env.sh"

echo "=== Running env module unit tests ==="

setup_test_env

# 1. Test parsing valid env file
test_env="${TEST_TMPDIR}/.env"
cat <<'EOF' > "${test_env}"
BUZZ_IMAGE=ghcr.io/block/buzz@sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6
EXPOSURE_MODE=local
BUZZ_HTTP_PORT=3000
BUZZ_DOMAIN=127.0.0.1
RELAY_URL=ws://127.0.0.1:3000
BUZZ_MEDIA_BASE_URL=http://127.0.0.1:3000/media
BUZZ_MEDIA_SERVER_DOMAIN=127.0.0.1
BUZZ_CORS_ORIGINS=http://127.0.0.1:3000,http://localhost:3000
BUZZ_REQUIRE_AUTH_TOKEN=true
BUZZ_REQUIRE_RELAY_MEMBERSHIP=true
BUZZ_AUTO_MIGRATE=false
BUZZ_GIT_CONFORMANCE_PROBE=true
RELAY_OWNER_PUBKEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
BUZZ_RELAY_PRIVATE_KEY=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
BUZZ_GIT_HOOK_HMAC_SECRET=1111222233334444555566667777888899990000111122223333444455556666
POSTGRES_USER=buzz
POSTGRES_DB=buzz
POSTGRES_PASSWORD=secretpostgres12345678901234567890
REDIS_PASSWORD=secretredis123456789012345678901234
BUZZ_S3_ACCESS_KEY=secretminioaccess1234567890123456
BUZZ_S3_SECRET_KEY=secretminiosecret1234567890123456
BUZZ_S3_BUCKET=buzz-media
EOF
chmod 0600 "${test_env}"

parse_env_file "${test_env}"
validate_env_map
assert_equals "local" "${PARSED_ENV[EXPOSURE_MODE]}" "Parsed exposure mode matches"
assert_equals "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" "${PARSED_ENV[RELAY_OWNER_PUBKEY]}" "Parsed owner pubkey matches"

# 2. Test unknown key rejection
bad_env="${TEST_TMPDIR}/bad.env"
cat <<'EOF' > "${bad_env}"
UNKNOWN_UNALLOWED_KEY=badvalue
EOF
chmod 0600 "${bad_env}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${bad_env}"

# 3. Test CHANGE_ME placeholder rejection
bad_env2="${TEST_TMPDIR}/bad2.env"
cat <<'EOF' > "${bad_env2}"
RELAY_OWNER_PUBKEY=CHANGE_ME
EOF
chmod 0600 "${bad_env2}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${bad_env2}"

# 4. Test dangerous shell metacharacter rejection
bad_env3="${TEST_TMPDIR}/bad3.env"
cat <<'EOF' > "${bad_env3}"
RELAY_OWNER_PUBKEY=$(whoami)
EOF
chmod 0600 "${bad_env3}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${bad_env3}"

# 5. Test loose permissions rejection (0644 must fail with exit code 2)
loose_env="${TEST_TMPDIR}/loose.env"
cp "${test_env}" "${loose_env}"
chmod 0644 "${loose_env}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${loose_env}"

# 6. Test symlinked .env file rejection (exit code 2)
symlink_env="${TEST_TMPDIR}/symlink.env"
ln -s "${test_env}" "${symlink_env}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${symlink_env}"

# 7. Test auth token false rejection (closed-relay policy)
no_auth_env="${TEST_TMPDIR}/no_auth.env"
cp "${test_env}" "${no_auth_env}"
chmod 0600 "${no_auth_env}"
sed -i 's/BUZZ_REQUIRE_AUTH_TOKEN=true/BUZZ_REQUIRE_AUTH_TOKEN=false/' "${no_auth_env}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${no_auth_env} && validate_env_map"

# 8. Test membership false rejection (closed-relay policy)
no_mem_env="${TEST_TMPDIR}/no_mem.env"
cp "${test_env}" "${no_mem_env}"
chmod 0600 "${no_mem_env}"
sed -i 's/BUZZ_REQUIRE_RELAY_MEMBERSHIP=true/BUZZ_REQUIRE_RELAY_MEMBERSHIP=false/' "${no_mem_env}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${no_mem_env} && validate_env_map"

# 9. Test mode-derived URL mismatch rejection
mismatch_url_env="${TEST_TMPDIR}/mismatch_url.env"
cp "${test_env}" "${mismatch_url_env}"
chmod 0600 "${mismatch_url_env}"
sed -i 's/RELAY_URL=ws:\/\/127.0.0.1:3000/RELAY_URL=ws:\/\/127.0.0.1:9999/' "${mismatch_url_env}"
assert_status 2 bash -c "source ${SCRIPT_DIR}/lib/buzz-deploy/common.sh && source ${SCRIPT_DIR}/lib/buzz-deploy/env.sh && parse_env_file ${mismatch_url_env} && validate_env_map"

teardown_test_env

echo "PASS: Env module unit tests verified."
