#!/usr/bin/env bash
# lib/buzz-deploy/env.sh - Allowlisted .env parsing, serialization, and cross-field fail-closed validation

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
  "BUZZ_IMAGE"
  "EXPOSURE_MODE"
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

# Parse .env into key-value map without shell evaluation
parse_env_file() {
  local env_path="$1"
  if [[ ! -f "${env_path}" ]]; then
    die 2 ".env file does not exist at ${env_path}"
  fi

  if [[ -L "${env_path}" ]]; then
    die 2 ".env file at ${env_path} must not be a symlink"
  fi

  # Refuse unsafe file ownership
  local file_uid current_uid
  file_uid="$(stat -c "%u" "${env_path}" 2>/dev/null || stat -f "%u" "${env_path}")"
  current_uid="$(id -u)"
  if [[ "${file_uid}" != "${current_uid}" && "${current_uid}" != "0" ]]; then
    die 2 ".env file is owned by UID ${file_uid}, expected UID ${current_uid}"
  fi

  # Check file permissions (must be strictly 0600 or 0400)
  local mode
  mode="$(stat -c "%a" "${env_path}" 2>/dev/null || stat -f "%Lp" "${env_path}")"
  if [[ "${mode}" != "600" && "${mode}" != "400" ]]; then
    die 2 ".env permissions (${mode}) are loose; expected 0600."
  fi

  declare -g -A PARSED_ENV=()
  local line_num=0
  local line

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line_num=$((line_num + 1))
    line="$(echo "${line}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    [[ -z "${line}" || "${line}" == "#"* ]] && continue

    if [[ "${line}" != *"="* ]]; then
      die 2 "Syntax error in ${env_path} at line ${line_num}: line missing '='"
    fi

    local key="${line%%=*}"
    local val="${line#*=}"

    if [[ "${val}" =~ ^\"(.*)\"$ ]] || [[ "${val}" =~ ^\'(.*)\'$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi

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

    if [[ "${val}" == *"CHANGE_ME"* ]]; then
      die 2 "Placeholder value 'CHANGE_ME' found for key '${key}' in ${env_path}"
    fi

    if [[ "${val}" == *'$'* || "${val}" == *'`'* || "${val}" == *';'* || "${val}" == *'&'* || "${val}" == *'|'* || "${val}" == *'<'* || "${val}" == *'>'* ]]; then
      die 2 "Potentially unsafe character in key '${key}' value in ${env_path}"
    fi

    PARSED_ENV["${key}"]="${val}"
  done < "${env_path}"
}

# Validate parsed environment map (strict cross-field safety schema)
validate_env_map() {
  for req in "${REQUIRED_NON_EMPTY_KEYS[@]}"; do
    local val="${PARSED_ENV[${req}]:-}"
    if [[ -z "${val}" ]]; then
      die 2 "Required configuration key '${req}' is missing or empty"
    fi
  done

  # Validate exposure mode
  local mode="${PARSED_ENV[EXPOSURE_MODE]}"
  if [[ "${mode}" != "local" && "${mode}" != "public-tls" ]]; then
    die 2 "EXPOSURE_MODE must be 'local' or 'public-tls', got '${mode}'"
  fi

  # Validate closed-relay booleans
  for bool_key in "BUZZ_REQUIRE_AUTH_TOKEN" "BUZZ_REQUIRE_RELAY_MEMBERSHIP" "BUZZ_AUTO_MIGRATE" "BUZZ_GIT_CONFORMANCE_PROBE"; do
    local bval="${PARSED_ENV[${bool_key}]:-}"
    if [[ "${bval}" != "true" && "${bval}" != "false" ]]; then
      die 2 "Boolean configuration key '${bool_key}' must be strictly 'true' or 'false', got '${bval}'"
    fi
  done

  # Validate closed-relay enforcement
  if [[ "${PARSED_ENV[BUZZ_REQUIRE_AUTH_TOKEN]:-}" != "true" ]]; then
    die 2 "BUZZ_REQUIRE_AUTH_TOKEN must be strictly 'true' for fail-closed security"
  fi
  if [[ "${PARSED_ENV[BUZZ_REQUIRE_RELAY_MEMBERSHIP]:-}" != "true" ]]; then
    die 2 "BUZZ_REQUIRE_RELAY_MEMBERSHIP must be strictly 'true' for fail-closed security"
  fi

  # Validate image digest pinning
  local img="${PARSED_ENV[BUZZ_IMAGE]}"
  if [[ "${img}" != *"@sha256:"* ]]; then
    die 2 "BUZZ_IMAGE must specify an immutable sha256 digest pin (@sha256:...)"
  fi

  # Validate ports
  for port_key in "BUZZ_HTTP_PORT" "CADDY_HTTP_PORT" "CADDY_HTTPS_PORT"; do
    local pval="${PARSED_ENV[${port_key}]:-}"
    if [[ -n "${pval}" ]]; then
      if ! [[ "${pval}" =~ ^[0-9]+$ ]] || [[ "${pval}" -lt 1 || "${pval}" -gt 65535 ]]; then
        die 2 "Port configuration '${port_key}' must be an integer between 1 and 65535, got '${pval}'"
      fi
    fi
  done

  # Mode specific validations
  if [[ "${mode}" == "public-tls" ]]; then
    local state_file="${STATE_DIR:-${REPO_ROOT}/.buzz-deploy}/state.env"
    if [[ ! -f "${state_file}" ]]; then
      die 4 "Public TLS exposure mode requires accepted public exposure consent recorded in protected state file (${state_file})."
    fi
    local pub_accepted=""
    pub_accepted="$(grep "^PUBLIC_EXPOSURE_ACCEPTED=" "${state_file}" 2>/dev/null | cut -d'=' -f2 || true)"
    if [[ "${pub_accepted}" != "true" ]]; then
      die 4 "Public TLS exposure mode requires PUBLIC_EXPOSURE_ACCEPTED=true in protected state file (${state_file})."
    fi

    local domain="${PARSED_ENV[BUZZ_DOMAIN]:-}"
    if [[ -z "${domain}" ]]; then
      die 2 "BUZZ_DOMAIN is required for public-tls exposure mode"
    fi
    if [[ "${domain}" == "127.0.0.1" || "${domain}" == "localhost" || "${domain}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      die 2 "Invalid domain '${domain}': public-tls mode requires an FQDN, not localhost or raw IP"
    fi
    if ! [[ "${domain}" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
      die 2 "Invalid domain '${domain}': must be a valid FQDN"
    fi
  fi

  # Validate URLs
  local relay_url="${PARSED_ENV[RELAY_URL]:-}"
  if [[ -n "${relay_url}" ]]; then
    if ! [[ "${relay_url}" =~ ^wss?:// ]]; then
      die 2 "RELAY_URL must begin with ws:// or wss://, got '${relay_url}'"
    fi
  fi

  local media_url="${PARSED_ENV[BUZZ_MEDIA_BASE_URL]:-}"
  if [[ -n "${media_url}" ]]; then
    if ! [[ "${media_url}" =~ ^https?:// ]]; then
      die 2 "BUZZ_MEDIA_BASE_URL must begin with http:// or https://, got '${media_url}'"
    fi
  fi

  # Validate mode-derived fields match mode, domain, and ports exactly
  if [[ "${mode}" == "local" ]]; then
    local port="${PARSED_ENV[BUZZ_HTTP_PORT]:-3000}"
    local exp_domain="127.0.0.1"
    local exp_relay="ws://127.0.0.1:${port}"
    local exp_media="http://127.0.0.1:${port}/media"
    local exp_cors="http://127.0.0.1:${port},http://localhost:${port}"

    if [[ "${PARSED_ENV[BUZZ_DOMAIN]:-}" != "${exp_domain}" ]]; then
      die 2 "BUZZ_DOMAIN in local mode must be '${exp_domain}', got '${PARSED_ENV[BUZZ_DOMAIN]:-}'"
    fi
    if [[ "${PARSED_ENV[RELAY_URL]:-}" != "${exp_relay}" ]]; then
      die 2 "RELAY_URL in local mode must be '${exp_relay}', got '${PARSED_ENV[RELAY_URL]:-}'"
    fi
    if [[ "${PARSED_ENV[BUZZ_MEDIA_BASE_URL]:-}" != "${exp_media}" ]]; then
      die 2 "BUZZ_MEDIA_BASE_URL in local mode must be '${exp_media}', got '${PARSED_ENV[BUZZ_MEDIA_BASE_URL]:-}'"
    fi
    if [[ "${PARSED_ENV[BUZZ_MEDIA_SERVER_DOMAIN]:-}" != "${exp_domain}" ]]; then
      die 2 "BUZZ_MEDIA_SERVER_DOMAIN in local mode must be '${exp_domain}', got '${PARSED_ENV[BUZZ_MEDIA_SERVER_DOMAIN]:-}'"
    fi
    if [[ "${PARSED_ENV[BUZZ_CORS_ORIGINS]:-}" != "${exp_cors}" ]]; then
      die 2 "BUZZ_CORS_ORIGINS in local mode must be '${exp_cors}', got '${PARSED_ENV[BUZZ_CORS_ORIGINS]:-}'"
    fi
  else
    local domain="${PARSED_ENV[BUZZ_DOMAIN]:-}"
    local https_port="${PARSED_ENV[CADDY_HTTPS_PORT]:-443}"
    local exp_relay exp_media exp_cors

    if [[ "${https_port}" == "443" ]]; then
      exp_relay="wss://${domain}"
      exp_media="https://${domain}/media"
      exp_cors="https://${domain}"
    else
      exp_relay="wss://${domain}:${https_port}"
      exp_media="https://${domain}:${https_port}/media"
      exp_cors="https://${domain}:${https_port}"
    fi

    if [[ "${PARSED_ENV[RELAY_URL]:-}" != "${exp_relay}" ]]; then
      die 2 "RELAY_URL in public-tls mode must be '${exp_relay}', got '${PARSED_ENV[RELAY_URL]:-}'"
    fi
    if [[ "${PARSED_ENV[BUZZ_MEDIA_BASE_URL]:-}" != "${exp_media}" ]]; then
      die 2 "BUZZ_MEDIA_BASE_URL in public-tls mode must be '${exp_media}', got '${PARSED_ENV[BUZZ_MEDIA_BASE_URL]:-}'"
    fi
    if [[ "${PARSED_ENV[BUZZ_MEDIA_SERVER_DOMAIN]:-}" != "${domain}" ]]; then
      die 2 "BUZZ_MEDIA_SERVER_DOMAIN in public-tls mode must be '${domain}', got '${PARSED_ENV[BUZZ_MEDIA_SERVER_DOMAIN]:-}'"
    fi
    if [[ "${PARSED_ENV[BUZZ_CORS_ORIGINS]:-}" != "${exp_cors}" ]]; then
      die 2 "BUZZ_CORS_ORIGINS in public-tls mode must be '${exp_cors}', got '${PARSED_ENV[BUZZ_CORS_ORIGINS]:-}'"
    fi
  fi

  # Validate Nostr pubkey & private key (64 hex)
  local owner_key="${PARSED_ENV[RELAY_OWNER_PUBKEY]}"
  if ! is_valid_hex64 "${owner_key}"; then
    die 2 "RELAY_OWNER_PUBKEY must be a 64-character hexadecimal Nostr pubkey"
  fi

  local relay_priv="${PARSED_ENV[BUZZ_RELAY_PRIVATE_KEY]}"
  if ! is_valid_hex64 "${relay_priv}"; then
    die 2 "BUZZ_RELAY_PRIVATE_KEY must be a 64-character hexadecimal key"
  fi

  # Validate secret lengths
  for sec_key in "BUZZ_GIT_HOOK_HMAC_SECRET" "POSTGRES_PASSWORD" "REDIS_PASSWORD" "BUZZ_S3_ACCESS_KEY" "BUZZ_S3_SECRET_KEY"; do
    local sval="${PARSED_ENV[${sec_key}]}"
    if [[ ${#sval} -lt 16 ]]; then
      die 2 "Secret '${sec_key}' is too short (minimum 16 characters required)"
    fi
  done

  # Validate S3 bucket name
  local bucket="${PARSED_ENV[BUZZ_S3_BUCKET]}"
  if ! [[ "${bucket}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]]; then
    die 2 "Invalid S3 bucket name '${bucket}'"
  fi
}
