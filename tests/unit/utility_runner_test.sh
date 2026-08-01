#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_REPO_ROOT="${SCRIPT_DIR}"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running utility runner unit tests ==="

source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/compose.sh"
source "${SCRIPT_DIR}/lib/buzz-deploy/utility_runner.sh"

# 1. Test image digest resolution for filesystem and minio_client
FS_DIGEST="$(get_utility_image_digest "filesystem")"
if [[ "${FS_DIGEST}" != "alpine@sha256:beefdbd8a1da6d2915566fde36db9db0b524eb737fc57cd1367effd16dc0d06d" ]]; then
  echo "FAIL: Unexpected filesystem utility digest: ${FS_DIGEST}" >&2
  exit 1
fi

MC_DIGEST="$(get_utility_image_digest "minio_client")"
if [[ "${MC_DIGEST}" != "minio/mc@sha256:a7fe349ef4bd8521fb8497f55c6042871b2ae640607cf99d9bede5e9bdf11727" ]]; then
  echo "FAIL: Unexpected minio_client utility digest: ${MC_DIGEST}" >&2
  exit 1
fi

# 2. Test mount path validation (reject non-absolute path or paths outside transaction dir)
set +e
( validate_staging_mount_path "relative/path" 2>/dev/null )
PATH_RES=$?
set -e
if [[ ${PATH_RES} -eq 0 ]]; then
  echo "FAIL: validate_staging_mount_path should reject relative path" >&2
  exit 1
fi

# 3. MinIO runner must keep a read-only rootfs while providing only a narrow,
# non-executable writable config tmpfs and a fixed shell command interface.
SCRIPT_DIR="${TEST_REPO_ROOT}"
setup_test_env
RUNNER_REPO="${TEST_TMPDIR}/repo"
RUNNER_BIN="${TEST_TMPDIR}/runner-bin"
mkdir -p "${RUNNER_BIN}" "${TEST_TMPDIR}/staging"
(
  cd "${RUNNER_REPO}"
  ./buzz-deploy init --non-interactive --mode local \
    --owner-pubkey 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
)

cat > "${RUNNER_BIN}/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "compose" && "$*" == *"config --format json"* ]]; then
  printf '%s\n' '{"networks":{"buzz-net":{"name":"buzz-disp-unit_buzz-net"}}}'
  exit 0
fi
if [[ "${1:-}" == "run" ]]; then
  printf '%s\n' "$*" > "$(dirname "$0")/captured-args"
  for arg in "$@"; do
    if [[ "${arg}" == *":/run/buzz-credentials/minio:ro" ]]; then
      credential_file="${arg%%:*}"
      stat -c '%a' "${credential_file}" > "$(dirname "$0")/captured-credential-mode"
    fi
  done
  exit 0
fi
exit 1
MOCK
chmod +x "${RUNNER_BIN}/docker"

FIXTURE_SECRET="$(sed -n 's/^BUZZ_S3_SECRET_KEY=//p' "${RUNNER_REPO}/deploy/compose/.env")"
PATH="${RUNNER_BIN}:${PATH}" BUZZ_TEST_MODE=1 BUZZ_PROJECT_NAME=buzz-disp-unit \
  run_minio_utility local "${RUNNER_REPO}/deploy/compose/.env" "${TEST_TMPDIR}/staging" \
  minio-backup

RUN_ARGS="$(cat "${RUNNER_BIN}/captured-args")"
assert_not_contains "${RUN_ARGS}" "${FIXTURE_SECRET}" "MinIO secret leaked into Docker command metadata"
assert_contains "${RUN_ARGS}" "--read-only" "MinIO runner root filesystem must stay read-only"
assert_contains "${RUN_ARGS}" "--security-opt no-new-privileges:true" "MinIO runner must set no-new-privileges"
assert_contains "${RUN_ARGS}" "--cap-drop ALL" "MinIO runner must drop all capabilities"
assert_contains "${RUN_ARGS}" "--tmpfs /mc-config:rw,noexec,nosuid,nodev,size=8m,mode=0700" "MinIO config tmpfs contract missing"
assert_contains "${RUN_ARGS}" "--network buzz-disp-unit_buzz-net" "MinIO runner network scope mismatch"
assert_contains "${RUN_ARGS}" "--entrypoint /bin/sh" "MinIO runner fixed shell entrypoint missing"
assert_contains "${RUN_ARGS}" ":/run/buzz-credentials/minio:ro" "MinIO credential file mount missing"
assert_contains "${RUN_ARGS}" "/opt/buzz/utility-entrypoint.sh minio-backup" "MinIO fixed operation command missing"
assert_equals "400" "$(cat "${RUNNER_BIN}/captured-credential-mode")" "MinIO credential file mode must be 0400"
if find "${RUNNER_REPO}/.buzz-deploy/tmp" -maxdepth 2 -name minio -print -quit | grep -q .; then
  echo "FAIL: Transaction-scoped MinIO credential file remained after utility exit" >&2
  exit 1
fi

if grep -Eq 'mc[[:space:]]+alias[[:space:]]+set' "${RUNNER_REPO}/lib/buzz-deploy/utility_entrypoint.sh"; then
  echo "FAIL: MinIO entrypoint passes credentials through a child process argument vector" >&2
  exit 1
fi

if grep -Eq 'python3[[:space:]]+-[[:space:]]+"\$\{config_json\}"' \
  "${RUNNER_REPO}/lib/buzz-deploy/utility_runner.sh"; then
  echo "FAIL: Interpolated Compose JSON, including secrets, is passed through Python argv" >&2
  exit 1
fi

if ! grep -Eq 'trap[[:space:]]+[^#]*(EXIT|RETURN)' \
  "${RUNNER_REPO}/lib/buzz-deploy/utility_runner.sh"; then
  echo "FAIL: MinIO credential lifecycle has no always-run cleanup trap" >&2
  exit 1
fi

set +e
(
  PATH="${RUNNER_BIN}:${PATH}" BUZZ_TEST_MODE=1 BUZZ_PROJECT_NAME=buzz-disp-unit \
    run_minio_utility local "${RUNNER_REPO}/deploy/compose/.env" "${TEST_TMPDIR}/staging" attacker-operation
) >/dev/null 2>&1
INVALID_CMD_STATUS=$?
set -e
if [[ ${INVALID_CMD_STATUS} -eq 0 ]]; then
  echo "FAIL: MinIO runner accepted a command outside the fixed shell interface" >&2
  exit 1
fi

teardown_test_env

echo "PASS: Utility runner unit tests passed."
