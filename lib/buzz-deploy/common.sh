#!/usr/bin/env bash
# lib/buzz-deploy/common.sh - Common utilities, logging, atomic writes, locking, and provenance verification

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

REPO_ROOT="${REPO_ROOT:-$(resolve_repo_root)}"
: "${STATE_DIR:=${REPO_ROOT}/.buzz-deploy}"
: "${LOCK_FILE:=${STATE_DIR}/operation.lock}"

log_info() {
  echo "[INFO] $*"
}

# Derive wrapper-owned native Docker platform contract (linux/amd64 or linux/arm64)
get_docker_platform() {
  local override="${BUZZ_DOCKER_PLATFORM:-${DOCKER_DEFAULT_PLATFORM:-}}"
  if [[ -n "${override}" ]]; then
    if [[ "${override}" != "linux/amd64" && "${override}" != "linux/arm64" ]]; then
      die 4 "Unsupported or malformed Docker platform override '${override}'. Allowed platforms: linux/amd64, linux/arm64."
    fi
    echo "${override}"
    return 0
  fi

  local host_arch
  host_arch="$(uname -m)"
  case "${host_arch}" in
    x86_64|amd64)
      echo "linux/amd64"
      ;;
    aarch64|arm64)
      echo "linux/arm64"
      ;;
    *)
      die 4 "Unsupported host architecture '${host_arch}'. Allowed architectures: x86_64/amd64, aarch64/arm64."
      ;;
  esac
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
  OP_LOCK_DEPTH=0
  if [[ -f "${LOCK_FILE}" ]]; then
    flock -u "${LOCK_FD}" 2>/dev/null || true
  fi
  exit "${code}"
}

# Ensure .buzz-deploy directory exists with strict 0700 permissions and no symlinks
ensure_state_dir() {
  if [[ -L "${STATE_DIR}" ]]; then
    die 4 "State directory '${STATE_DIR}' must not be a symlink."
  fi

  local current_uid
  current_uid="$(id -u)"

  if [[ -d "${STATE_DIR}" ]]; then
    local dir_uid dir_mode
    dir_uid="$(stat -c "%u" "${STATE_DIR}" 2>/dev/null || stat -f "%u" "${STATE_DIR}")"
    if [[ "${dir_uid}" != "${current_uid}" && "${current_uid}" != "0" ]]; then
      die 4 "State directory '${STATE_DIR}' is owned by UID ${dir_uid}, expected UID ${current_uid}."
    fi
    chmod 0700 "${STATE_DIR}"
  else
    local old_umask
    old_umask="$(umask)"
    umask 077
    mkdir -p "${STATE_DIR}"
    chmod 0700 "${STATE_DIR}"
    umask "${old_umask}"
  fi

  if [[ -L "${STATE_DIR}/tmp" ]]; then
    die 4 "State temporary directory '${STATE_DIR}/tmp' must not be a symlink."
  fi
  if [[ ! -d "${STATE_DIR}/tmp" ]]; then
    local old_umask
    old_umask="$(umask)"
    umask 077
    mkdir -p "${STATE_DIR}/tmp"
    chmod 0700 "${STATE_DIR}/tmp"
    umask "${old_umask}"
  else
    chmod 0700 "${STATE_DIR}/tmp"
  fi
}

# Atomic file write with mode 0600
atomic_write() {
  local target_path="$1"
  local content="$2"
  local target_dir
  target_dir="$(dirname "${target_path}")"

  if [[ -L "${target_path}" ]]; then
    die 4 "Target file '${target_path}' must not be a symlink."
  fi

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

# Re-entrant exclusive operation locking
LOCK_FD=200
OP_LOCK_DEPTH=0

acquire_op_lock() {
  ensure_state_dir
  if [[ "${OP_LOCK_DEPTH}" -eq 0 ]]; then
    eval "exec ${LOCK_FD}>\"${LOCK_FILE}\""
    if ! flock -n "${LOCK_FD}"; then
      log_err "Another buzz-deploy operation is currently in progress."
      exit 4
    fi
  fi
  OP_LOCK_DEPTH=$((OP_LOCK_DEPTH + 1))
}

release_op_lock() {
  if [[ "${OP_LOCK_DEPTH}" -gt 0 ]]; then
    OP_LOCK_DEPTH=$((OP_LOCK_DEPTH - 1))
    if [[ "${OP_LOCK_DEPTH}" -eq 0 ]]; then
      if [[ -f "${LOCK_FILE}" ]]; then
        flock -u "${LOCK_FD}" 2>/dev/null || true
      fi
    fi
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
    head -c 32 /dev/urandom | xxd -p | tr -d '\n'
  fi
}

# Validate 64-hex string
is_valid_hex64() {
  local val="$1"
  [[ "${val}" =~ ^[0-9a-fA-F]{64}$ ]]
}

# Redact secret patterns from input stream / text
redact_secrets() {
  sed -E \
    -e 's/(POSTGRES_PASSWORD|REDIS_PASSWORD|BUZZ_S3_SECRET_KEY|BUZZ_S3_ACCESS_KEY|BUZZ_RELAY_PRIVATE_KEY|BUZZ_GIT_HOOK_HMAC_SECRET|RELAY_OWNER_PUBKEY)=[^ ]+/\1=[REDACTED]/g' \
    -e 's/("?(POSTGRES_PASSWORD|REDIS_PASSWORD|BUZZ_S3_SECRET_KEY|BUZZ_S3_ACCESS_KEY|BUZZ_RELAY_PRIVATE_KEY|BUZZ_GIT_HOOK_HMAC_SECRET|RELAY_OWNER_PUBKEY|password)"?\s*:\s*)"[^"]+"/\1"[REDACTED]"/g' \
    -e 's/(-a\s+|--password\s+)[^ ]+/\1[REDACTED]/g'
}

# Revalidate lock schema, file hashes, and image override digests
verify_provenance_and_locks() {
  local lock_file="${REPO_ROOT}/deploy/upstream.lock.json"
  local images_override="${REPO_ROOT}/deploy/overrides/compose.images.yml"
  local caddy_images_override="${REPO_ROOT}/deploy/overrides/compose.caddy.images.yml"

  local local_override="${REPO_ROOT}/deploy/overrides/compose.local.yml"

  if [[ ! -f "${lock_file}" ]]; then
    die 4 "Lock file missing: ${lock_file}"
  fi

  if [[ ! -f "${images_override}" ]]; then
    die 4 "Images override missing: ${images_override}"
  fi

  if [[ ! -f "${caddy_images_override}" ]]; then
    die 4 "Caddy images override missing: ${caddy_images_override}"
  fi

  if [[ ! -f "${local_override}" ]]; then
    die 4 "Local compose override missing: ${local_override}"
  fi

  # Validate lock schema, file hashes, exact service membership, and image overrides
  local check_result=0
  python3 - "${lock_file}" "${REPO_ROOT}" "${images_override}" "${caddy_images_override}" "${local_override}" << 'EOF'
import json, hashlib, sys, os, re

lock_path = sys.argv[1]
repo_root = sys.argv[2]
images_ov_path = sys.argv[3]
caddy_ov_path = sys.argv[4]
local_ov_path = sys.argv[5]

with open(lock_path) as f:
    lock = json.load(f)

if lock.get("schema") != 2:
    sys.exit(1)

expected_files = {
    "deploy/compose/.env.example",
    "deploy/compose/Caddyfile",
    "deploy/compose/README.upstream.md",
    "deploy/compose/compose.caddy.yml",
    "deploy/compose/compose.yml",
    "deploy/compose/run.upstream.sh"
}

files_in_lock = set()
for entry in lock.get("files", []):
    rel_path = entry.get("destination")
    files_in_lock.add(rel_path)
    expected_hash = entry.get("sha256")
    full_path = os.path.join(repo_root, rel_path)
    if not os.path.exists(full_path) or os.path.islink(full_path):
        sys.exit(2)
    with open(full_path, "rb") as f:
        actual_hash = hashlib.sha256(f.read()).hexdigest()
    if actual_hash != expected_hash:
        sys.exit(3)

if files_in_lock != expected_files:
    sys.exit(1)

expected_services = {"relay", "postgres", "redis", "minio", "minio-init", "caddy"}
images = lock.get("images", {})
if set(images.keys()) != expected_services:
    sys.exit(1)

for svc, details in images.items():
    source = details.get("source", "")
    runtime = details.get("runtime", "")
    platforms = details.get("platforms", [])
    if not source or not runtime or not re.search(r"@sha256:[0-9a-f]{64}$", runtime):
        sys.exit(4)
    if not isinstance(platforms, list) or len(platforms) != 2 or set(platforms) != {"linux/amd64", "linux/arm64"}:
        sys.exit(4)

utilities = lock.get("utilities", {})
if set(utilities) != {"filesystem", "minio_client"}:
    sys.exit(4)
for ut_name, details in utilities.items():
    runtime = details.get("runtime", "")
    platforms = details.get("platforms", [])
    if not runtime or not re.search(r"@sha256:[0-9a-f]{64}$", runtime):
        sys.exit(4)
    if not isinstance(platforms, list) or len(platforms) != 2 or set(platforms) != {"linux/amd64", "linux/arm64"}:
        sys.exit(4)

expected_capabilities = {
    "filesystem": {"sh", "tar", "sha256sum", "mkdir", "cp", "rm", "install", "chown", "chmod", "preserve_ownership_mode"},
    "minio_client": {"sh", "sed", "mc"},
}
for ut_name, expected in expected_capabilities.items():
    details = utilities[ut_name]
    capabilities = details.get("capabilities")
    if details.get("capability_version") != 1:
        sys.exit(4)
    if not isinstance(capabilities, list) or len(capabilities) != len(expected) or set(capabilities) != expected:
        sys.exit(4)

def parse_simple_yaml(path):
    svcs = {}
    cur = None
    with open(path) as f:
        for line in f:
            l = line.strip()
            if not l or l.startswith("#"):
                continue
            if line.startswith("  ") and not line.startswith("    ") and l.endswith(":"):
                cur = l[:-1]
                svcs[cur] = {}
            elif line.startswith("    ") and cur and ":" in l:
                k, v = l.split(":", 1)
                svcs[cur][k.strip()] = v.strip()
    return svcs

base_ov = parse_simple_yaml(images_ov_path)
caddy_ov = parse_simple_yaml(caddy_ov_path)

base_expected = {"relay", "postgres", "redis", "minio", "minio-init"}
if set(base_ov.keys()) != base_expected:
    sys.exit(5)

if "caddy" in base_ov or "helper" in base_ov:
    sys.exit(5)

if set(caddy_ov.keys()) != {"caddy"}:
    sys.exit(5)

for svc in base_expected:
    img = base_ov[svc].get("image", "")
    if img != images[svc]["runtime"]:
        sys.exit(6)

if caddy_ov["caddy"].get("image", "") != images["caddy"]["runtime"]:
    sys.exit(6)
EOF
  check_result=$?

  if [[ ${check_result} -eq 1 ]]; then
    die 4 "Lock file schema invalid in ${lock_file}"
  elif [[ ${check_result} -eq 2 ]]; then
    die 4 "Missing or invalid vendored file specified in ${lock_file}"
  elif [[ ${check_result} -eq 3 ]]; then
    die 4 "File hash mismatch for vendored bundle in ${lock_file}"
  elif [[ ${check_result} -eq 4 ]]; then
    die 4 "Image runtime digest pin or platform specifications invalid in ${lock_file}"
  elif [[ ${check_result} -eq 5 ]]; then
    die 4 "Image override files schema membership invalid"
  elif [[ ${check_result} -eq 6 ]]; then
    die 4 "Image override value does not match lock runtime pin"
  elif [[ ${check_result} -ne 0 ]]; then
    die 4 "Provenance verification failed with status ${check_result}"
  fi
}
