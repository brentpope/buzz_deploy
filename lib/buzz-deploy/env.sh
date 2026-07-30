#!/usr/bin/env bash
# lib/buzz-deploy/env.sh - Allowlisted .env parsing, serialization, and validation

set -euo pipefail

# Required and allowed keys in deploy/compose/.env
ALLOWED_ENV_KEYS=(
  "BUZZ_IMAGE"
  "EXPOSURE_MODE"
  "BUZZ_HTTP_PORT"
  "CADDY_HTTP_PORT"
  "CADDY_HTTPS_PORT"
  "BUZZ_DOMAIN"
  "RELAY_URL"
  "BUZZ_MEDIA_BASE_URL"
  "BUZZ_MEDIA_SERVER_DOMAIN"
  "BUZZ_CORS_ORIGINS"
  "BUZZ_REQUIRE_AUTH_TOKEN"
  "BUZZ_REQUIRE_RELAY_MEMBERSHIP"
  "BUZZ_AUTO_MIGRATE"
  "BUZZ_GIT_CONFORMANCE_PROBE"
  "RELAY_OWNER_PUBKEY"
  "BUZZ_RELAY_PRIVATE_KEY"
  "BUZZ_GIT_HOOK_HMAC_SECRET"
  "POSTGRES_USER"
  "POSTGRES_DB"
  "POSTGRES_PASSWORD"
  "REDIS_PASSWORD"
  "BUZZ_S3_ACCESS_KEY"
  "BUZZ_S3_SECRET_KEY"
  "BUZZ_S3_BUCKET"
)

REQUIRED_NON_EMPTY_KEYS=(
  "RELAY_OWNER_PUBKEY"
  "BUZZ_RELAY_PRIVATE_KEY"
  "BUZZ_GIT_HOOK_HMAC_SECRET"
  "POSTGRES_PASSWORD"
  "REDIS_PASSWORD"
  "BUZZ_S3_ACCESS_KEY"
  "BUZZ_S3_SECRET_KEY"
)

# Parse .env into key-value map without shell evaluation
parse_env_file() {
  local env_path="$1"
  if [[ ! -f "${env_path}" ]]; then
    die 2 ".env file does not exist at ${env_path}"
  fi

  # Check file permissions (must be 0600 or 0400)
  local mode
  mode="$(stat -c "%a" "${env_path}" 2>/dev/null || stat -f "%Lp" "${env_path}")"
  if [[ "${mode}" != "600" && "${mode}" != "400" ]]; then
    log_warn ".env permissions (${mode}) are loose; expected 0600."
  fi

  declare -g -A PARSED_ENV=()
  local line_num=0
  local line

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line_num=$((line_num + 1))
    # Strip leading/trailing whitespace
    line="$(echo "${line}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    # Ignore empty lines and comments
    [[ -z "${line}" || "${line}" == "#"* ]] && continue

    if [[ "${line}" != *"="* ]]; then
      die 2 "Syntax error in ${env_path} at line ${line_num}: line missing '='"
    fi

    local key="${line%%=*}"
    local val="${line#*=}"

    # Remove quotes if present
    if [[ "${val}" =~ ^\"(.*)\"$ ]] || [[ "${val}" =~ ^\'(.*)\'$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi

    # Check key against allowlist
    local allowed=0
    for ak in "${ALLOWED_ENV_KEYS[@]}"; do
      if [[ "${key}" == "${ak}" ]]; then
        allowed=1
        break
      fi
    done
    if [[ ${allowed} -eq 0 ]]; then
      die 2 "Unknown key in ${env_path} at line ${line_num}: '${key}'"
    fi

    if [[ -n "${PARSED_ENV[${key}]:-}" ]]; then
      die 2 "Duplicate key in ${env_path}: '${key}'"
    fi

    # Check for forbidden characters / placeholders
    if [[ "${val}" == *"CHANGE_ME"* ]]; then
      die 2 "Placeholder value 'CHANGE_ME' found for key '${key}' in ${env_path}"
    fi

    if [[ "${val}" == *'$'* || "${val}" == *'`'* || "${val}" == *';'* || "${val}" == *'&'* || "${val}" == *'|'* || "${val}" == *'<'* || "${val}" == *'>'* ]]; then
      die 2 "Potentially unsafe character in key '${key}' value in ${env_path}"
    fi

    PARSED_ENV["${key}"]="${val}"
  done < "${env_path}"
}

# Validate parsed environment map
validate_env_map() {
  for req in "${REQUIRED_NON_EMPTY_KEYS[@]}"; do
    local val="${PARSED_ENV[${req}]:-}"
    if [[ -z "${val}" ]]; then
      die 2 "Required configuration key '${req}' is missing or empty"
    fi
  done

  # Validate owner pubkey (must be 64-character hex)
  local owner_key="${PARSED_ENV[RELAY_OWNER_PUBKEY]}"
  if ! [[ "${owner_key}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    die 2 "RELAY_OWNER_PUBKEY must be a 64-character hexadecimal Nostr pubkey"
  fi

  # Validate relay private key (must be 64-character hex)
  local relay_priv="${PARSED_ENV[BUZZ_RELAY_PRIVATE_KEY]}"
  if ! [[ "${relay_priv}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    die 2 "BUZZ_RELAY_PRIVATE_KEY must be a 64-character hexadecimal key"
  fi
}
