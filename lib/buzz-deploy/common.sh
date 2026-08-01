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

if [[ -z "${REPO_ROOT+x}" ]]; then
  REPO_ROOT="$(resolve_repo_root)"
fi
if [[ -z "${STATE_DIR+x}" ]]; then
  STATE_DIR="${REPO_ROOT}/.buzz-deploy"
fi
if [[ -z "${LOCK_FILE+x}" ]]; then
  LOCK_FILE="${STATE_DIR}/operation.lock"
fi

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
  local held_lock_depth="${OP_LOCK_DEPTH:-0}"
  OP_LOCK_DEPTH=0
  if [[ ${held_lock_depth} -gt 0 ]]; then
    if ! flock -u "${LOCK_FD}"; then
      log_err "Operation lock cleanup failed while handling the primary failure."
    fi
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
        if ! flock -u "${LOCK_FD}"; then
          log_err "Operation lock cleanup failed."
          return 4
        fi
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

# Generate secp256k1 Nostr owner keypair using OpenSSL
# Returns "private_hex:public_hex" (each 64-lowercase-hex chars)
# Never logs private material; cleans temp files on all paths
generate_nostr_owner_keypair() (
  local tmpdir
  umask 077
  tmpdir="$(mktemp -d)" || die 4 "mktemp failed"
  trap 'rm -rf "${tmpdir}" 2>/dev/null || true' EXIT

  local key_pem="${tmpdir}/key.pem"
  openssl ecparam -name secp256k1 -genkey -noout -out "${key_pem}" 2>/dev/null || {
    die 4 "OpenSSL secp256k1 key generation failed"
  }

  local key_text
  key_text="$(openssl ec -in "${key_pem}" -text -noout 2>/dev/null)" || {
    die 4 "OpenSSL ec -text failed to parse generated secp256k1 key"
  }

  local priv_raw
  priv_raw="$(echo "${key_text}" | sed -n '/^priv:/,/^pub:/p' | sed '1d;$d' | tr -d ' \t\n:')"

  local pub_raw
  pub_raw="$(echo "${key_text}" | sed -n '/^pub:/,/^ASN1/p' | sed '1d;$d' | tr -d ' \t\n:')"

  if [[ -z "${priv_raw}" || -z "${pub_raw}" ]]; then
    die 4 "Failed to parse OpenSSL secp256k1 key output: empty private or public key material"
  fi

  local private_hex="${priv_raw,,}"
  local public_hex="${pub_raw,,}"

  if [[ ${#private_hex} -eq 66 && "${private_hex:0:2}" == "00" ]]; then
    private_hex="${private_hex:2}"
  fi

  if ! is_valid_hex64 "${private_hex}"; then
    die 4 "Parsed private scalar invalid: expected 64 hex chars, got ${#private_hex}"
  fi

  if [[ "${public_hex:0:2}" != "04" ]]; then
    die 4 "Unsupported public key format: expected 04 (uncompressed) prefix"
  fi
  public_hex="${public_hex:2:64}"

  if ! is_valid_hex64 "${public_hex}"; then
    die 4 "Parsed x-only public key invalid: expected 64 hex chars, got ${#public_hex}"
  fi

  echo "${private_hex}:${public_hex}"
)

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
    "minio_client": {"sh", "mc"},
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

# Central invariant for every state-changing operation after first activation.
# The operation name controls only explicit recovery transitions where
# repository target B may differ from immutable active A.
require_stable_active_deployment() {
  local operation="$1"
  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  local state_file="${STATE_DIR}/state.env"

  verify_provenance_and_locks
  ensure_state_dir

  local required_file
  for required_file in "${active_lock}" "${env_file}" "${state_file}"; do
    if [[ ! -f "${required_file}" || -L "${required_file}" ]]; then
      die 4 "${operation} requires stable deployment file: ${required_file}"
    fi
  done
  if ! python3 "${REPO_ROOT}/lib/buzz-deploy/archive_protocol.py" validate-lock --lock-file "${active_lock}" >/dev/null; then
    die 4 "${operation} refused: active deployment lock is corrupt or has non-exact provenance membership."
  fi

  local restore_journal="${STATE_DIR}/restore-in-progress.json"
  local upgrade_journal="${STATE_DIR}/upgrade-in-progress.json"
  local reconfigure_journal="${STATE_DIR}/reconfigure-in-progress.json"
  if [[ -e "${reconfigure_journal}" ]]; then
    die 4 "${operation} refused while a reconfigure transaction is incomplete: ${reconfigure_journal}"
  fi
  if [[ -e "${restore_journal}" ]]; then
    if [[ "${operation}" == "restore-resume" ]]; then
      local restore_phase=""
      if ! restore_phase="$(python3 -c 'import json,sys; value=json.load(open(sys.argv[1])); phase=value.get("phase"); assert isinstance(phase,str); print(phase)' "${restore_journal}")"; then
        die 4 "restore resume refused: restore journal is corrupt."
      fi
      if [[ "${restore_phase}" != "RECOVERY_REQUIRED" ]]; then
        die 4 "restore resume refused: journal is not in RECOVERY_REQUIRED state."
      fi
    else
      die 4 "${operation} refused while a restore transaction is incomplete: ${restore_journal}"
    fi
  fi
  if [[ -e "${upgrade_journal}" ]]; then
    local upgrade_phase=""
    if [[ "${operation}" == "restore" || "${operation}" == "restore-resume" ]]; then
      if ! upgrade_phase="$(python3 -c 'import json,sys; value=json.load(open(sys.argv[1])); phase=value.get("phase"); assert isinstance(phase,str); print(phase)' "${upgrade_journal}")"; then
        die 4 "restore refused: upgrade journal is corrupt."
      fi
      if [[ "${upgrade_phase}" != "RECOVERED_ACTIVE" && "${upgrade_phase}" != "RECOVERING_ACTIVE" ]]; then
        die 4 "restore refused: upgrade recovery has not returned to stable active A."
      fi
    else
      die 4 "${operation} refused while an upgrade transaction is incomplete: ${upgrade_journal}"
    fi
  fi

  case "${operation}" in
    upgrade|upgrade-backup|restore|restore-resume)
      ;;
    *)
      if ! cmp -s "${active_lock}" "${repo_lock}"; then
        die 4 "${operation} refused: active deployment lock diverges from repository provenance."
      fi
      ;;
  esac

  parse_env_file "${env_file}"
  validate_env_map
  local configured_mode="${PARSED_ENV[EXPOSURE_MODE]}"
  if ! python3 - "${state_file}" "${configured_mode}" "${PROJECT_NAME:-buzz-prod}" <<'EOF'; then
import sys
state = {}
with open(sys.argv[1]) as source:
    for line in source:
        line = line.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            raise SystemExit(1)
        key, value = line.split("=", 1)
        if key in state:
            raise SystemExit(1)
        state[key] = value
expected = {"EXPOSURE_MODE", "PUBLIC_EXPOSURE_ACCEPTED", "INITIALIZED_AT", "SCHEMA_VERSION", "PROJECT_NAME"}
if set(state) != expected:
    raise SystemExit(1)
if state["SCHEMA_VERSION"] != "2" or state["EXPOSURE_MODE"] != sys.argv[2] or state["PROJECT_NAME"] != sys.argv[3]:
    raise SystemExit(1)
if state["PUBLIC_EXPOSURE_ACCEPTED"] not in {"true", "false"}:
    raise SystemExit(1)
if sys.argv[2] == "public-tls" and state["PUBLIC_EXPOSURE_ACCEPTED"] != "true":
    raise SystemExit(1)
EOF
    die 4 "${operation} refused: local state/config/project identity is corrupt or divergent."
  fi

  case "${operation}" in
    migrate|members-add|members-remove|backup|upgrade|upgrade-backup|reconfigure)
      local running_services
      if ! running_services="$(run_docker_compose ps --services --filter status=running)"; then
        die 4 "${operation} refused: active deployment readiness could not be queried."
      fi
      local required_service
      local -a required_services=(relay postgres redis minio)
      if [[ "${configured_mode}" == "public-tls" ]]; then
        required_services+=(caddy)
      fi
      for required_service in "${required_services[@]}"; do
        if ! grep -Fxq "${required_service}" <<< "${running_services}"; then
          die 4 "${operation} refused: active service '${required_service}' is not running."
        fi
      done
      ;;
  esac
}
