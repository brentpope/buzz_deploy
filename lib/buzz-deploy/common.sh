#!/usr/bin/env bash
# lib/buzz-deploy/common.sh - Common utilities, logging, atomic writes, and locking

set -euo pipefail

# Determine repository root directory
resolve_repo_root() {
  local source="${BASH_SOURCE[0]}"
  local dir=""
  while [[ -h "${source}" ]]; do
    dir="$(cd -P "$(dirname "${source}")" && pwd)"
    source="$(readlink "${source}")"
    [[ "${source}" != /* ]] && source="${dir}/${source}"
  done
  cd -P "$(dirname "$(dirname "$(dirname "${source}")")")" && pwd
}

REPO_ROOT="$(resolve_repo_root)"
STATE_DIR="${REPO_ROOT}/.buzz-deploy"
LOCK_FILE="${STATE_DIR}/operation.lock"

log_info() {
  echo "[INFO] $*"
}

log_warn() {
  echo "[WARN] $*" >&2
}

log_err() {
  echo "[ERROR] $*" >&2
}

die() {
  local code="$1"
  shift
  log_err "$*"
  release_op_lock
  exit "${code}"
}

# Ensure .buzz-deploy directory exists with 0700 permissions
ensure_state_dir() {
  local old_umask
  old_umask="$(umask)"
  umask 077
  if [[ ! -d "${STATE_DIR}" ]]; then
    mkdir -p "${STATE_DIR}"
    chmod 0700 "${STATE_DIR}"
  fi
  if [[ ! -d "${STATE_DIR}/tmp" ]]; then
    mkdir -p "${STATE_DIR}/tmp"
    chmod 0700 "${STATE_DIR}/tmp"
  fi
  umask "${old_umask}"
}

# Atomic file write with mode 0600
atomic_write() {
  local target_path="$1"
  local content="$2"
  local target_dir
  target_dir="$(dirname "${target_path}")"
  
  local old_umask
  old_umask="$(umask)"
  umask 077

  if [[ ! -d "${target_dir}" ]]; then
    mkdir -p "${target_dir}"
    chmod 0700 "${target_dir}"
  fi

  local tmp_file
  tmp_file="$(mktemp "${target_dir}/.tmp.XXXXXX")"
  chmod 0600 "${tmp_file}"
  printf "%s\n" "${content}" > "${tmp_file}"
  mv -f "${tmp_file}" "${target_path}"

  umask "${old_umask}"
}

# Exclusive operation locking
LOCK_FD=200
acquire_op_lock() {
  ensure_state_dir
  eval "exec ${LOCK_FD}>\"${LOCK_FILE}\""
  if ! flock -n "${LOCK_FD}"; then
    log_err "Another buzz-deploy operation is currently in progress."
    exit 4
  fi
}

release_op_lock() {
  if [[ -f "${LOCK_FILE}" ]]; then
    flock -u "${LOCK_FD}" 2>/dev/null || true
  fi
}

# Compare semver or dotted version strings (v1 >= v2 returns 0, else 1)
version_ge() {
  local v1="$1"
  local v2="$2"
  if [[ "${v1}" == "${v2}" ]]; then
    return 0
  fi
  local sorted
  sorted="$(printf '%s\n%s\n' "${v1}" "${v2}" | sort -V | tail -n 1)"
  if [[ "${sorted}" == "${v1}" ]]; then
    return 0
  else
    return 1
  fi
}

# Generate high-entropy hex secret (64 hex characters = 256 bits)
generate_secret_hex() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  else
    # Fallback to /dev/urandom if openssl unavailable in environment
    head -c 32 /dev/urandom | xxd -p | tr -d '\n'
  fi
}

# Validate 64-hex string
is_valid_hex64() {
  local val="$1"
  [[ "${val}" =~ ^[0-9a-fA-F]{64}$ ]]
}

# Redact secret patterns from input
redact_secrets() {
  sed -E \
    -e 's/(POSTGRES_PASSWORD|REDIS_PASSWORD|BUZZ_S3_SECRET_KEY|BUZZ_RELAY_PRIVATE_KEY|BUZZ_GIT_HOOK_HMAC_SECRET)=[^ ]+/\1=[REDACTED]/g' \
    -e 's/("?[a-zA-Z0-9_]*password"?\s*:\s*)"[^"]+"/\1"[REDACTED]"/g'
}
