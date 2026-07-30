#!/usr/bin/env bash
# lib/buzz-deploy/doctor.sh - Static & Docker preflight checks

set -euo pipefail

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

  # Default to both static and docker checks if neither specified
  if [[ ${check_static} -eq 0 && ${check_docker} -eq 0 ]]; then
    check_static=1
    check_docker=1
  fi

  local errors=0

  if [[ ${check_static} -eq 1 ]]; then
    echo "=== Running Static Preflight Doctor ==="

    # 1. OS check
    local os
    os="$(uname -s)"
    if [[ "${os}" != "Linux" ]]; then
      log_warn "Host OS is '${os}'; officially supported baseline is Linux (Ubuntu 24.04 / Debian 12+)."
    else
      log_info "OS: Linux (OK)"
    fi

    # 2. Bash version check (>= 4.4)
    local bash_ver="${BASH_VERSION:-}"
    if version_ge "${bash_ver}" "4.4"; then
      log_info "Bash Version: ${bash_ver} (OK)"
    else
      log_err "Bash Version ${bash_ver} is below minimum 4.4"
      ((errors++))
    fi

    # 3. OpenSSL check
    if command -v openssl >/dev/null 2>&1; then
      log_info "OpenSSL: $(openssl version) (OK)"
    else
      log_warn "OpenSSL binary not found; falling back to /dev/urandom for secret generation."
    fi

    # 4. Lock file integrity check
    local lock_file="${REPO_ROOT}/deploy/upstream.lock.json"
    if [[ -f "${lock_file}" ]]; then
      log_info "Lock file: ${lock_file} present (OK)"
    else
      log_err "Missing lock file at ${lock_file}"
      ((errors++))
    fi

    # 5. .env validation if present
    local env_file="${REPO_ROOT}/deploy/compose/.env"
    if [[ -f "${env_file}" ]]; then
      parse_env_file "${env_file}"
      validate_env_map
      log_info "Configuration file ${env_file} is valid (OK)"
    else
      log_info "No .env file found (run './buzz-deploy init' to onboard)"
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

    # Check Docker Compose plugin version
    local compose_ver
    compose_ver="$(docker compose version --short 2>/dev/null || echo "0.0.0")"
    log_info "Docker Compose Version: ${compose_ver}"
    if version_ge "${compose_ver}" "2.24.4"; then
      log_info "Docker Compose version >= 2.24.4 (OK)"
    else
      log_err "Docker Compose version ${compose_ver} is below required 2.24.4"
      die 3 "Docker Compose v2.24.4+ is required"
    fi
  fi

  if [[ ${errors} -gt 0 ]]; then
    return 1
  fi
  return 0
}
