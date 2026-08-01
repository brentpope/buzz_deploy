#!/usr/bin/env bash
# lib/buzz-deploy/doctor.sh - Static & Docker preflight checks

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=lib/buzz-deploy/compose.sh
source "${SCRIPT_DIR}/compose.sh"
# shellcheck source=lib/buzz-deploy/utility_runner.sh
source "${SCRIPT_DIR}/utility_runner.sh"

run_doctor() {
  local check_static=0
  local check_docker=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --static)
        check_static=1
        shift
        ;;
      --docker)
        check_docker=1
        shift
        ;;
      *)
        die 2 "Unknown doctor flag: $1"
        ;;
    esac
  done

  if [[ ${check_static} -eq 0 && ${check_docker} -eq 0 ]]; then
    check_static=1
    check_docker=1
  fi

  local errors=0

  if [[ ${check_static} -eq 1 ]]; then
    echo "=== Running Static Preflight Doctor ==="

    local os
    os="$(uname -s)"
    if [[ "${os}" != "Linux" ]]; then
      log_warn "Host OS is '${os}'; officially supported baseline is Linux (Ubuntu 24.04 / Debian 12+)."
    else
      log_info "OS: Linux (OK)"
    fi

    local bash_ver="${BASH_VERSION:-}"
    if version_ge "${bash_ver}" "4.4"; then
      log_info "Bash Version: ${bash_ver} (OK)"
    else
      log_err "Bash Version ${bash_ver} is below minimum 4.4"
      ((errors++))
    fi

    if command -v openssl >/dev/null 2>&1; then
      log_info "OpenSSL: $(openssl version) (OK)"
    else
      log_warn "OpenSSL binary not found; falling back to /dev/urandom for secret generation."
    fi

    local lock_file="${REPO_ROOT}/deploy/upstream.lock.json"
    if [[ -f "${lock_file}" ]]; then
      log_info "Lock file: ${lock_file} present (OK)"
      verify_provenance_and_locks
      log_info "Lock schema, file hashes, and image digest pins verified (OK)"
    else
      log_err "Missing lock file at ${lock_file}"
      ((errors++))
    fi

    local env_file="${REPO_ROOT}/deploy/compose/.env"
    if [[ -f "${env_file}" ]]; then
      parse_env_file "${env_file}"
      validate_env_map
      log_info "Configuration file ${env_file} is valid (OK)"
    else
      log_info "No .env file found (run './buzz-deploy init' to onboard)"
    fi

    # Check python archive protocol module syntax
    if python3 -m py_compile "${SCRIPT_DIR}/archive_protocol.py" >/dev/null 2>&1; then
      log_info "Archive protocol v2 module syntax verified (OK)"
    else
      log_err "Archive protocol v2 module has syntax errors"
      ((errors++))
    fi

    if [[ ${errors} -eq 0 ]]; then
      log_info "Static preflight checks passed."
    fi
  fi

  if [[ ${check_docker} -eq 1 ]]; then
    echo "=== Running Docker Preflight Doctor ==="

    if ! command -v docker >/dev/null 2>&1; then
      log_err "Docker executable not found on host."
      log_err "Docker Engine (>= 24.0) and Docker Compose plugin (>= 2.24.4) are required to run containers."
      if [[ ${check_static} -eq 1 ]]; then
        log_warn "Docker is unavailable on this host; static contracts passed but runtime container commands will fail."
        return 3
      fi
      die 3 "Docker executable not found"
    fi

    if ! docker info >/dev/null 2>&1; then
      log_err "Docker daemon is not running or current user lacks permission to access /var/run/docker.sock"
      die 3 "Docker daemon unreachable"
    else
      log_info "Docker Daemon: reachable (OK)"
    fi

    local engine_ver
    engine_ver="$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo "0.0.0")"
    log_info "Docker Engine Version: ${engine_ver}"
    if version_ge "${engine_ver}" "24.0.0"; then
      log_info "Docker Engine version >= 24.0 (OK)"
    else
      log_err "Docker Engine version ${engine_ver} is below required 24.0"
      ((errors++))
    fi

    local compose_ver
    compose_ver="$(docker compose version --short 2>/dev/null || echo "0.0.0")"
    log_info "Docker Compose Version: ${compose_ver}"
    if version_ge "${compose_ver}" "2.24.4"; then
      log_info "Docker Compose version >= 2.24.4 (OK)"
    else
      log_err "Docker Compose version ${compose_ver} is below required 2.24.4"
      ((errors++))
    fi

    local env_file="${REPO_ROOT}/deploy/compose/.env"
    if [[ -f "${env_file}" ]]; then
      parse_env_file "${env_file}"
      validate_env_map
      if run_docker_compose config --quiet 2>/dev/null; then
        log_info "Docker Compose syntax render: valid (OK)"
      else
        log_err "Docker Compose syntax rendering failed ('docker compose config' reported errors)"
        ((errors++))
      fi
    fi

    local platform
    platform="$(get_docker_platform)"
    log_info "Docker Platform Contract: ${platform} (OK)"

    # Probe filesystem utility image & capability contract
    log_info "Probing filesystem utility container capabilities..."
    local fs_util_img
    fs_util_img="$(get_utility_image_digest "filesystem")"
    if docker run --rm --platform "${platform}" --read-only --security-opt no-new-privileges:true --network none "${fs_util_img}" sh -c "tar --version && echo test | sha256sum" >/dev/null 2>&1; then
      log_info "Filesystem utility container image probed successfully (${fs_util_img:0:30}...) (OK)"
    else
      log_err "Filesystem utility container capability probe failed for ${fs_util_img}"
      ((errors++))
    fi

    # Probe MinIO client utility image
    log_info "Probing MinIO client utility container..."
    local minio_util_img
    minio_util_img="$(get_utility_image_digest "minio_client")"
    local host_uid host_gid
    host_uid="$(id -u)"
    host_gid="$(id -g)"
    if docker run --rm \
      --entrypoint /bin/sh \
      --platform "${platform}" \
      --user "${host_uid}:${host_gid}" \
      --read-only \
      --security-opt no-new-privileges:true \
      --cap-drop ALL \
      --network none \
      --tmpfs "/mc-config:rw,noexec,nosuid,nodev,size=8m,mode=0700,uid=${host_uid},gid=${host_gid}" \
      -e MC_CONFIG_DIR=/mc-config \
      "${minio_util_img}" \
      -c 'mc --version && test -w "${MC_CONFIG_DIR}"' >/dev/null 2>&1; then
      log_info "MinIO client utility container probed successfully (${minio_util_img:0:30}...) (OK)"
    else
      log_err "MinIO client utility container probe failed for ${minio_util_img}"
      ((errors++))
    fi
  fi

  if [[ ${errors} -gt 0 ]]; then
    return 1
  fi
  return 0
}
