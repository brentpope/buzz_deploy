#!/usr/bin/env bash
# lib/buzz-deploy/compose.sh - Central Docker Compose argument builder and service helpers

set -euo pipefail

_BUZZ_INTERNAL_RUNTIME_OVERRIDE=""
_BUZZ_INTERNAL_CADDY_RUNTIME_OVERRIDE=""

activate_runtime_lock_override() {
  local lock_file="$1"
  local transaction_dir="$2"
  if [[ ! -f "${lock_file}" || -L "${lock_file}" ]]; then
    die 4 "Runtime lock override must be a regular file: ${lock_file}"
  fi
  if [[ ! -d "${transaction_dir}" || -L "${transaction_dir}" ]]; then
    die 4 "Runtime override transaction directory is invalid: ${transaction_dir}"
  fi
  if ! python3 "${REPO_ROOT}/lib/buzz-deploy/archive_protocol.py" validate-lock --lock-file "${lock_file}" >/dev/null; then
    die 4 "Runtime lock override schema is invalid: ${lock_file}"
  fi

  local override_file="${transaction_dir}/compose.active-images.json"
  local caddy_override_file="${transaction_dir}/compose.active-caddy-image.json"
  if [[ -e "${override_file}" || -L "${override_file}" || -e "${caddy_override_file}" || -L "${caddy_override_file}" ]]; then
    die 4 "Runtime override output already exists in ${transaction_dir}"
  fi
  python3 - "${lock_file}" "${override_file}" "${caddy_override_file}" <<'EOF'
import json, os, sys
with open(sys.argv[1]) as source:
    lock = json.load(source)
document = {
    "services": {
        service: {"image": details["runtime"]}
        for service, details in lock["images"].items()
        if service != "caddy"
    }
}
descriptor = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
with os.fdopen(descriptor, "w") as output:
    json.dump(document, output, sort_keys=True)
    output.write("\n")
caddy_document = {"services": {"caddy": {"image": lock["images"]["caddy"]["runtime"]}}}
descriptor = os.open(sys.argv[3], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
with os.fdopen(descriptor, "w") as output:
    json.dump(caddy_document, output, sort_keys=True)
    output.write("\n")
EOF
  _BUZZ_INTERNAL_RUNTIME_OVERRIDE="${override_file}"
  _BUZZ_INTERNAL_CADDY_RUNTIME_OVERRIDE="${caddy_override_file}"
  UTILITY_LOCK_FILE_OVERRIDE="${lock_file}"
}

clear_runtime_lock_override() {
  _BUZZ_INTERNAL_RUNTIME_OVERRIDE=""
  _BUZZ_INTERNAL_CADDY_RUNTIME_OVERRIDE=""
  UTILITY_LOCK_FILE_OVERRIDE=""
}

# Project name (fixed to buzz-prod in production; overridable ONLY in test mode)
if [[ "${BUZZ_TEST_MODE:-0}" == "1" && -n "${BUZZ_PROJECT_NAME:-}" ]]; then
  PROJECT_NAME="${BUZZ_PROJECT_NAME}"
else
  PROJECT_NAME="buzz-prod"
fi

# Returns array of docker compose file flags in fixed required order
build_compose_args() {
  local mode="$1"
  local env_file="${2:-${BUZZ_COMPOSE_ENV_FILE:-${REPO_ROOT}/deploy/compose/.env}}"
  local base_compose="${REPO_ROOT}/deploy/compose/compose.yml"
  local images_override="${REPO_ROOT}/deploy/overrides/compose.images.yml"
  local caddy_images_override="${REPO_ROOT}/deploy/overrides/compose.caddy.images.yml"
  local local_override="${REPO_ROOT}/deploy/overrides/compose.local.yml"
  local caddy_override="${REPO_ROOT}/deploy/compose/compose.caddy.yml"

  verify_provenance_and_locks

  if [[ ! -f "${base_compose}" ]]; then
    die 2 "Base compose file missing: ${base_compose}"
  fi
  if [[ ! -f "${images_override}" ]]; then
    die 2 "Images override missing: ${images_override}"
  fi
  if [[ ! -f "${caddy_images_override}" ]]; then
    die 2 "Caddy images override missing: ${caddy_images_override}"
  fi
  if [[ ! -f "${env_file}" ]]; then
    die 4 "Configuration file missing. Please run './buzz-deploy init' first."
  fi

  declare -g -a COMPOSE_CMD_ARGS=()
  COMPOSE_CMD_ARGS=(
    "-p" "${PROJECT_NAME}"
    "--env-file" "${env_file}"
    "-f" "${base_compose}"
  )
  if [[ -n "${_BUZZ_INTERNAL_RUNTIME_OVERRIDE}" ]]; then
    COMPOSE_CMD_ARGS+=("-f" "${_BUZZ_INTERNAL_RUNTIME_OVERRIDE}")
  else
    COMPOSE_CMD_ARGS+=("-f" "${images_override}")
  fi

  if [[ "${mode}" == "local" ]]; then
    if [[ ! -f "${local_override}" ]]; then
      die 2 "Local override missing: ${local_override}"
    fi
    COMPOSE_CMD_ARGS+=("-f" "${local_override}")
  elif [[ "${mode}" == "public-tls" ]]; then
    if [[ ! -f "${caddy_override}" ]]; then
      die 2 "Caddy override missing: ${caddy_override}"
    fi
    COMPOSE_CMD_ARGS+=("-f" "${caddy_override}")
    if [[ -n "${_BUZZ_INTERNAL_RUNTIME_OVERRIDE}" ]]; then
      COMPOSE_CMD_ARGS+=("-f" "${_BUZZ_INTERNAL_CADDY_RUNTIME_OVERRIDE}")
    else
      COMPOSE_CMD_ARGS+=("-f" "${caddy_images_override}")
    fi
  else
    die 2 "Invalid exposure mode '${mode}'"
  fi
}

# Run docker compose wrapper with prerequisite, version, provenance, and controlled environment checks
run_docker_compose() {
  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker executable not found on host. Docker Engine & Compose v2.24.4+ are required."
  fi

  local compose_ver
  compose_ver="$(docker compose version --short 2>/dev/null || echo "0.0.0")"
  if ! version_ge "${compose_ver}" "2.24.4"; then
    die 3 "Docker Compose version ${compose_ver} is below minimum required 2.24.4"
  fi

  verify_provenance_and_locks

  local env_file="${BUZZ_COMPOSE_ENV_FILE:-${REPO_ROOT}/deploy/compose/.env}"
  parse_env_file "${env_file}"
  validate_env_map
  local mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"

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
    BUZZ_TEST_MODE="${BUZZ_TEST_MODE:-0}" \
    BUZZ_PROJECT_NAME="${BUZZ_PROJECT_NAME:-}" \
    BUZZ_COMPOSE_ENV_FILE="${BUZZ_COMPOSE_ENV_FILE:-}" \
    GITHUB_RUN_ID="${GITHUB_RUN_ID:-}" \
    docker compose "${COMPOSE_CMD_ARGS[@]}" "$@"
}
