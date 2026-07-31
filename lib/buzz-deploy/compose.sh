#!/usr/bin/env bash
# lib/buzz-deploy/compose.sh - Central Docker Compose argument builder and service helpers

set -euo pipefail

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
    "-f" "${images_override}"
  )

  if [[ "${mode}" == "local" ]]; then
    if [[ ! -f "${local_override}" ]]; then
      die 2 "Local override missing: ${local_override}"
    fi
    COMPOSE_CMD_ARGS+=("-f" "${local_override}")
  elif [[ "${mode}" == "public-tls" ]]; then
    if [[ ! -f "${caddy_override}" ]]; then
      die 2 "Caddy override missing: ${caddy_override}"
    fi
    COMPOSE_CMD_ARGS+=("-f" "${caddy_override}" "-f" "${caddy_images_override}")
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
