#!/usr/bin/env bash
# lib/buzz-deploy/utility_runner.sh - One-off utility container runner outside Compose

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${REPO_ROOT+x}" ]]; then
  REPO_ROOT="$(cd -P "${SCRIPT_DIR}/../.." && pwd)"
fi
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=lib/buzz-deploy/env.sh
source "${SCRIPT_DIR}/env.sh"
# shellcheck source=lib/buzz-deploy/compose.sh
source "${SCRIPT_DIR}/compose.sh"

get_utility_image_digest() {
  local utility_key="$1"
  local lock_file="${UTILITY_LOCK_FILE_OVERRIDE:-${REPO_ROOT}/deploy/upstream.lock.json}"

  if [[ ! -f "${lock_file}" ]]; then
    die 4 "Lock file missing: ${lock_file}"
  fi

  python3 - "${lock_file}" "${utility_key}" << 'EOF'
import json, sys
lock_file = sys.argv[1]
key = sys.argv[2]
with open(lock_file) as f:
    data = json.load(f)
util = data.get("utilities", {}).get(key, {})
runtime = util.get("runtime", "")
if not runtime:
    sys.exit(1)
print(runtime)
EOF
}

resolve_managed_resource_name() {
  local mode="$1"
  local env_file="$2"
  local resource_kind="$3"
  local resource_key="$4"

  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker executable not found on host."
  fi

  if [[ "${resource_kind}" != "volumes" && "${resource_kind}" != "networks" ]]; then
    die 4 "Unsupported Compose resource kind '${resource_kind}'."
  fi

  build_compose_args "${mode}" "${env_file}"

  local platform
  platform="$(get_docker_platform)"

  env -i \
    PATH="${PATH}" \
    HOME="${HOME:-}" \
    USER="${USER:-}" \
    TMPDIR="${TMPDIR:-/tmp}" \
    TERM="${TERM:-xterm}" \
    DOCKER_HOST="${DOCKER_HOST:-}" \
    DOCKER_CONTEXT="${DOCKER_CONTEXT:-}" \
    DOCKER_CERT_PATH="${DOCKER_CERT_PATH:-}" \
    DOCKER_TLS_VERIFY="${DOCKER_TLS_VERIFY:-}" \
    DOCKER_DEFAULT_PLATFORM="${platform}" \
    BUZZ_DOCKER_PLATFORM="${platform}" \
    docker compose "${COMPOSE_CMD_ARGS[@]}" config --format json 2>/dev/null \
    | python3 -c '
import json, sys
kind, key = sys.argv[1:]
config = json.load(sys.stdin)
resources = config.get(kind, {})
if key not in resources or not resources[key].get("name"):
    raise SystemExit(1)
print(resources[key]["name"])
' "${resource_kind}" "${resource_key}"
}

resolve_managed_volume_name() {
  local mode="$1"
  local env_file="$2"
  local vol_key="$3"

  resolve_managed_resource_name "${mode}" "${env_file}" volumes "${vol_key}"
}

resolve_managed_network_name() {
  local mode="$1"
  local env_file="$2"
  local net_key="$3"

  resolve_managed_resource_name "${mode}" "${env_file}" networks "${net_key}"
}

inspect_managed_volume() {
  local physical_vol_name="$1"
  local expected_label_val="$2"

  if [[ -z "${physical_vol_name}" ]]; then
    die 4 "Cannot inspect empty volume name."
  fi

  local insp_out
  insp_out="$(docker volume inspect "${physical_vol_name}" 2>/dev/null || true)"
  if [[ -z "${insp_out}" || "${insp_out}" == "[]" ]]; then
    die 4 "Managed volume '${physical_vol_name}' does not exist on Docker host."
  fi

  local check_status=0
  python3 - "${insp_out}" "${expected_label_val}" << 'EOF' || check_status=$?
import json, sys
data = json.loads(sys.argv[1])
expected_label = sys.argv[2]
if not isinstance(data, list) or len(data) == 0:
    sys.exit(1)
vol = data[0]
labels = vol.get("Labels") or {}
if labels.get("com.buzz.volume") != expected_label:
    sys.exit(2)
EOF

  if [[ ${check_status} -eq 1 ]]; then
    die 4 "Volume inspection output invalid for '${physical_vol_name}'."
  elif [[ ${check_status} -eq 2 ]]; then
    die 4 "Volume '${physical_vol_name}' lacks required label com.buzz.volume=${expected_label_val}."
  fi
}

validate_staging_mount_path() {
  local host_path="$1"
  if [[ "${host_path}" != /* ]]; then
    die 4 "Host mount path '${host_path}' must be absolute."
  fi
  if [[ -L "${host_path}" ]]; then
    die 4 "Host mount path '${host_path}' must not be a symlink."
  fi
  # Host mount path must reside within STATE_DIR or REPO_ROOT/tmp or explicit test state dir
  local canonical_state
  canonical_state="$(cd -P "${STATE_DIR}" 2>/dev/null && pwd || echo "")"
  local canonical_host
  canonical_host="$(cd -P "$(dirname "${host_path}")" 2>/dev/null && pwd || echo "")"

  if [[ -n "${canonical_state}" && "${canonical_host}" != "${canonical_state}"* && "${host_path}" != "/tmp/"* ]]; then
    die 4 "Host mount path '${host_path}' is outside approved transaction directory."
  fi
}

run_filesystem_utility() {
  local mode="$1"
  local env_file="$2"
  local vol_key="$3"
  local expected_label_val="$4"
  local vol_mount_mode="$5"      # ro or rw
  local host_dir="$6"            # staging directory on host
  local host_mount_mode="$7"     # ro or rw
  local target_host_in_cont="$8" # container path for host_dir
  shift 8
  if [[ $# -ne 1 ]]; then
    die 4 "Filesystem utility requires exactly one fixed operation token."
  fi
  local operation="$1"
  case "${operation}" in
    backup-redis|backup-minio-tar|backup-git|backup-caddy-data|backup-caddy-config|restore-git|restore-redis|restore-caddy-data|restore-caddy-config|extract-minio)
      ;;
    *)
      die 4 "Unsupported filesystem utility operation '${operation}'."
      ;;
  esac

  local util_image
  util_image="$(get_utility_image_digest "filesystem")" || die 4 "Failed to get filesystem utility image digest."

  local physical_vol_name
  physical_vol_name="$(resolve_managed_volume_name "${mode}" "${env_file}" "${vol_key}")" || die 4 "Failed to resolve volume '${vol_key}'."

  inspect_managed_volume "${physical_vol_name}" "${expected_label_val}"
  validate_staging_mount_path "${host_dir}"

  local platform
  platform="$(get_docker_platform)"
  local entrypoint="${REPO_ROOT}/lib/buzz-deploy/utility_entrypoint.sh"

  env -i \
    PATH="${PATH}" \
    HOME="${HOME:-}" \
    USER="${USER:-}" \
    TMPDIR="${TMPDIR:-/tmp}" \
    TERM="${TERM:-xterm}" \
    DOCKER_HOST="${DOCKER_HOST:-}" \
    DOCKER_CONTEXT="${DOCKER_CONTEXT:-}" \
    DOCKER_CERT_PATH="${DOCKER_CERT_PATH:-}" \
    DOCKER_TLS_VERIFY="${DOCKER_TLS_VERIFY:-}" \
    DOCKER_DEFAULT_PLATFORM="${platform}" \
    BUZZ_DOCKER_PLATFORM="${platform}" \
    docker run --rm \
      --entrypoint /bin/sh \
      --platform "${platform}" \
      --read-only \
      --security-opt no-new-privileges:true \
      --cap-drop ALL \
      --cap-add CHOWN \
      --cap-add DAC_OVERRIDE \
      --cap-add FOWNER \
      --network none \
      --label "com.docker.compose.project=${PROJECT_NAME}" \
      --label "com.buzz.utility.operation=${operation}" \
      -v "${physical_vol_name}:/target/volume:${vol_mount_mode}" \
      -v "${host_dir}:${target_host_in_cont}:${host_mount_mode}" \
      -v "${entrypoint}:/opt/buzz/utility-entrypoint.sh:ro" \
      "${util_image}" \
      /opt/buzz/utility-entrypoint.sh "${operation}"
}

run_minio_utility() {
  local mode="$1"
  local env_file="$2"
  local host_dir="$3"
  local operation="${4:-}"
  if [[ $# -ne 4 || ( "${operation}" != "minio-backup" && "${operation}" != "minio-restore" ) ]]; then
    die 4 "MinIO utility requires exactly one fixed operation: minio-backup or minio-restore."
  fi

  local util_image
  util_image="$(get_utility_image_digest "minio_client")" || die 4 "Failed to get minio_client utility image digest."

  local physical_net_name
  physical_net_name="$(resolve_managed_network_name "${mode}" "${env_file}" "buzz-net")" || die 4 "Failed to resolve network 'buzz-net'."

  validate_staging_mount_path "${host_dir}"

  (
    parse_env_file "${env_file}"
    validate_env_map
    ensure_state_dir
    local credential_dir=""
    local credential_file=""

    cleanup_minio_credentials() {
      local original_status=$?
      local cleanup_status=0
      trap - EXIT INT TERM
      if [[ -n "${credential_file}" && -e "${credential_file}" ]]; then
        rm -f -- "${credential_file}" || cleanup_status=1
      fi
      if [[ -n "${credential_dir}" && -d "${credential_dir}" ]]; then
        rmdir -- "${credential_dir}" || cleanup_status=1
      fi
      if [[ ${cleanup_status} -ne 0 ]]; then
        log_err "Credential cleanup failed for MinIO utility transaction."
      fi
      if [[ ${original_status} -ne 0 ]]; then
        exit "${original_status}"
      fi
      exit "${cleanup_status}"
    }
    trap cleanup_minio_credentials EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    credential_dir="$(mktemp -d "${STATE_DIR}/tmp/minio-credentials.XXXXXX")"
    chmod 0700 "${credential_dir}"
    credential_file="${credential_dir}/minio"
    local old_umask
    old_umask="$(umask)"
    umask 077
    printf '%s\n%s\n%s\n' \
      "${PARSED_ENV[BUZZ_S3_ACCESS_KEY]}" \
      "${PARSED_ENV[BUZZ_S3_SECRET_KEY]}" \
      "${PARSED_ENV[BUZZ_S3_BUCKET]}" > "${credential_file}"
    chmod 0400 "${credential_file}"
    umask "${old_umask}"

    local platform
    platform="$(get_docker_platform)"
    local host_uid host_gid
    host_uid="$(id -u)"
    host_gid="$(id -g)"
    local entrypoint="${REPO_ROOT}/lib/buzz-deploy/utility_entrypoint.sh"
    local staging_mount_mode="rw"
    [[ "${operation}" == "minio-restore" ]] && staging_mount_mode="ro"

    env -i \
      PATH="${PATH}" \
      HOME="${HOME:-}" \
      USER="${USER:-}" \
      TMPDIR="${TMPDIR:-/tmp}" \
      TERM="${TERM:-xterm}" \
      DOCKER_HOST="${DOCKER_HOST:-}" \
      DOCKER_CONTEXT="${DOCKER_CONTEXT:-}" \
      DOCKER_CERT_PATH="${DOCKER_CERT_PATH:-}" \
      DOCKER_TLS_VERIFY="${DOCKER_TLS_VERIFY:-}" \
      DOCKER_DEFAULT_PLATFORM="${platform}" \
      BUZZ_DOCKER_PLATFORM="${platform}" \
      docker run --rm \
        --entrypoint /bin/sh \
        --platform "${platform}" \
        --user "${host_uid}:${host_gid}" \
        --read-only \
        --security-opt no-new-privileges:true \
        --cap-drop ALL \
        --tmpfs "/mc-config:rw,noexec,nosuid,nodev,size=8m,mode=0700,uid=${host_uid},gid=${host_gid}" \
        --network "${physical_net_name}" \
        --label "com.docker.compose.project=${PROJECT_NAME}" \
        --label "com.buzz.utility.operation=${operation}" \
        -v "${host_dir}:/staging:${staging_mount_mode}" \
        -v "${credential_file}:/run/buzz-credentials/minio:ro" \
        -v "${entrypoint}:/opt/buzz/utility-entrypoint.sh:ro" \
        "${util_image}" \
        /opt/buzz/utility-entrypoint.sh "${operation}"
  )
}
