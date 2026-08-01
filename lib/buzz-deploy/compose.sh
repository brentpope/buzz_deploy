#!/usr/bin/env bash
# lib/buzz-deploy/compose.sh - Central Docker Compose argument builder and service helpers

set -euo pipefail

_BUZZ_INTERNAL_RUNTIME_OVERRIDE=""
_BUZZ_INTERNAL_CADDY_RUNTIME_OVERRIDE=""
_BUZZ_INTERNAL_BUNDLE_ROOT=""

get_runtime_env_file() {
  if [[ -n "${_BUZZ_INTERNAL_BUNDLE_ROOT}" ]]; then
    printf '%s\n' "${_BUZZ_INTERNAL_BUNDLE_ROOT}/compose/.env"
  else
    printf '%s\n' "${REPO_ROOT}/deploy/compose/.env"
  fi
}

validate_active_runtime_bundle() {
  local bundle_root="$1"
  local lock_file="$2"
  if [[ ! -d "${bundle_root}" || -L "${bundle_root}" || ! -f "${bundle_root}/compose/.env" ]]; then
    die 4 "Active runtime bundle is missing or unsafe: ${bundle_root}"
  fi
  if find "${bundle_root}" -type l -print -quit | grep -q .; then
    die 4 "Active runtime bundle contains a forbidden symlink: ${bundle_root}"
  fi
  if ! cmp -s "${bundle_root}/active-lock.json" "${lock_file}"; then
    die 4 "Active runtime bundle lock does not match immutable active A."
  fi
  if ! python3 - "${bundle_root}" "${lock_file}" <<'EOF'
import hashlib, json, os, sys
bundle, lock_path = sys.argv[1:]
with open(lock_path) as source:
    lock = json.load(source)
for entry in lock["files"]:
    destination = entry["destination"]
    if destination.startswith("deploy/compose/"):
        path = os.path.join(bundle, destination.removeprefix("deploy/"))
    elif destination.startswith("deploy/overrides/"):
        path = os.path.join(bundle, destination.removeprefix("deploy/"))
    else:
        continue
    if not os.path.isfile(path) or os.path.islink(path):
        raise SystemExit(1)
    with open(path, "rb") as source:
        if hashlib.sha256(source.read()).hexdigest() != entry["sha256"]:
            raise SystemExit(1)
EOF
  then
    die 4 "Active runtime bundle files do not match immutable active A provenance."
  fi
}

record_active_runtime_bundle() {
  local lock_file="$1"
  local bundle_root="${STATE_DIR}/active-bundle"
  local new_bundle
  ensure_state_dir
  new_bundle="$(mktemp -d "${STATE_DIR}/tmp/active-bundle.XXXXXX")"
  chmod 0700 "${new_bundle}"
  cp -a "${REPO_ROOT}/deploy/compose" "${new_bundle}/compose"
  cp -a "${REPO_ROOT}/deploy/overrides" "${new_bundle}/overrides"
  cp "${lock_file}" "${new_bundle}/active-lock.json"
  find "${new_bundle}" -type d -exec chmod 0700 {} +
  find "${new_bundle}" -type f -exec chmod 0400 {} +
  validate_active_runtime_bundle "${new_bundle}" "${lock_file}"
  local old_bundle="${STATE_DIR}/tmp/active-bundle.previous"
  if [[ -e "${old_bundle}" ]]; then
    die 4 "Stale active runtime bundle swap path exists: ${old_bundle}"
  fi
  if [[ -d "${bundle_root}" ]]; then
    mv "${bundle_root}" "${old_bundle}"
  fi
  mv "${new_bundle}" "${bundle_root}"
  if [[ -d "${old_bundle}" ]]; then
    rm -rf -- "${old_bundle}" || die 4 "Prior active runtime bundle cleanup failed."
  fi
}

activate_runtime_bundle() {
  local bundle_root="$1"
  local lock_file="$2"
  validate_active_runtime_bundle "${bundle_root}" "${lock_file}"
  _BUZZ_INTERNAL_BUNDLE_ROOT="${bundle_root}"
}

clear_runtime_bundle() {
  _BUZZ_INTERNAL_BUNDLE_ROOT=""
}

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

# This literal is patched only inside a copied installation by the test-only
# launcher. The production CLI removes all ambient project overrides.
PROJECT_NAME="buzz-prod"

# Returns array of docker compose file flags in fixed required order
build_compose_args() {
  local mode="$1"
  local env_file="${2:-${REPO_ROOT}/deploy/compose/.env}"
  local compose_root="${REPO_ROOT}/deploy/compose"
  local override_root="${REPO_ROOT}/deploy/overrides"
  if [[ -n "${_BUZZ_INTERNAL_BUNDLE_ROOT}" ]]; then
    compose_root="${_BUZZ_INTERNAL_BUNDLE_ROOT}/compose"
    override_root="${_BUZZ_INTERNAL_BUNDLE_ROOT}/overrides"
  fi
  local base_compose="${compose_root}/compose.yml"
  local images_override="${override_root}/compose.images.yml"
  local caddy_images_override="${override_root}/compose.caddy.images.yml"
  local local_override="${override_root}/compose.local.yml"
  local caddy_override="${compose_root}/compose.caddy.yml"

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

  local env_file
  env_file="$(get_runtime_env_file)"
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
    GITHUB_RUN_ID="${GITHUB_RUN_ID:-}" \
    docker compose "${COMPOSE_CMD_ARGS[@]}" "$@"
}
