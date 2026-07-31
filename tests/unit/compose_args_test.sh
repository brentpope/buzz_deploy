#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/env.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/compose.sh"

echo "=== Running compose_args unit tests ==="

setup_test_env

# Create fake env file in isolated test repo
ENV_FILE="${REPO_ROOT}/deploy/compose/.env"
cat <<'EOF' > "${ENV_FILE}"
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
chmod 0600 "${ENV_FILE}"

# 1. Local mode compose args order
build_compose_args "local"
ARGS_STR="${COMPOSE_CMD_ARGS[*]}"

assert_contains "${ARGS_STR}" "-p buzz-prod" "Project name flag"
assert_contains "${ARGS_STR}" "deploy/compose/compose.yml" "Base compose file"
assert_contains "${ARGS_STR}" "deploy/overrides/compose.images.yml" "Images override file"
assert_contains "${ARGS_STR}" "deploy/overrides/compose.local.yml" "Local override file"
assert_not_contains "${ARGS_STR}" "compose.caddy.yml" "Caddy override must not be present in local mode"
assert_not_contains "${ARGS_STR}" "compose.caddy.images.yml" "Caddy images override must not be present in local mode"

# 2. Public-tls mode compose args order
build_compose_args "public-tls"
ARGS_STR_TLS="${COMPOSE_CMD_ARGS[*]}"

assert_contains "${ARGS_STR_TLS}" "deploy/compose/compose.caddy.yml" "Caddy override file"
assert_contains "${ARGS_STR_TLS}" "deploy/overrides/compose.caddy.images.yml" "Caddy images override file"
assert_not_contains "${ARGS_STR_TLS}" "compose.local.yml" "Local override must not be present in public-tls mode"

# 3. Platform contract derivation and override validation
HOST_ARCH="$(uname -m)"
if [[ "${HOST_ARCH}" == "x86_64" || "${HOST_ARCH}" == "amd64" ]]; then
  EXPECTED_NATIVE="linux/amd64"
elif [[ "${HOST_ARCH}" == "aarch64" || "${HOST_ARCH}" == "arm64" ]]; then
  EXPECTED_NATIVE="linux/arm64"
fi

DERIVED_PLATFORM="$(get_docker_platform)"
assert_equals "${EXPECTED_NATIVE}" "${DERIVED_PLATFORM}" "Native platform derivation for ${HOST_ARCH}"

# Test valid overrides
BUZZ_DOCKER_PLATFORM="linux/amd64" assert_equals "linux/amd64" "$(BUZZ_DOCKER_PLATFORM=linux/amd64 get_docker_platform)" "Valid amd64 override"
BUZZ_DOCKER_PLATFORM="linux/arm64" assert_equals "linux/arm64" "$(BUZZ_DOCKER_PLATFORM=linux/arm64 get_docker_platform)" "Valid arm64 override"

# Test invalid override rejection (must exit status 4)
assert_status 4 bash -c "source '${SCRIPT_DIR}/lib/buzz-deploy/common.sh'; BUZZ_DOCKER_PLATFORM=invalid_platform get_docker_platform"

teardown_test_env

echo "PASS: Compose args and platform contract unit tests verified."
