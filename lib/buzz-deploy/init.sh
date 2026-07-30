#!/usr/bin/env bash
# lib/buzz-deploy/init.sh - Safe initialization and interactive/non-interactive onboarding

set -euo pipefail

run_init() {
  local non_interactive=0
  local mode="local"
  local owner_pubkey=""
  local http_port="3000"
  local caddy_http_port="80"
  local caddy_https_port="443"
  local domain=""
  local accept_public_exposure=0
  local reconfigure=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --non-interactive)
        non_interactive=1
        shift
        ;;
      --mode)
        mode="$2"
        shift 2
        ;;
      --owner-pubkey)
        owner_pubkey="$2"
        shift 2
        ;;
      --http-port)
        http_port="$2"
        shift 2
        ;;
      --caddy-http-port)
        caddy_http_port="$2"
        shift 2
        ;;
      --caddy-https-port)
        caddy_https_port="$2"
        shift 2
        ;;
      --domain)
        domain="$2"
        shift 2
        ;;
      --accept-public-exposure)
        accept_public_exposure=1
        shift
        ;;
      --reconfigure)
        reconfigure=1
        shift
        ;;
      *)
        die 2 "Unknown init option: $1"
        ;;
    esac
  done

  acquire_op_lock

  local env_file="${REPO_ROOT}/deploy/compose/.env"
  local state_file="${STATE_DIR}/state.env"

  if [[ -f "${env_file}" && ${reconfigure} -eq 0 ]]; then
    die 4 "Configuration file ${env_file} already exists. Use 'buzz-deploy reconfigure' to update settings."
  fi

  # Interactive prompt if interactive
  if [[ ${non_interactive} -eq 0 && -t 0 ]]; then
    echo "=== Buzz Deploy Interactive Onboarding ==="
    echo "This wizard will configure your single-host Block Buzz deployment."
    echo ""

    if [[ -z "${owner_pubkey}" ]]; then
      read -rp "Enter your 64-hex Nostr owner public key: " owner_pubkey
    fi

    echo "Select exposure mode:"
    echo "  1) local (default: loopback 127.0.0.1 only)"
    echo "  2) public-tls (exposes upstream Caddy on ports 80/443)"
    read -rp "Choice [1]: " mode_choice
    if [[ "${mode_choice}" == "2" ]]; then
      mode="public-tls"
    else
      mode="local"
    fi

    if [[ "${mode}" == "local" ]]; then
      read -rp "Local HTTP port [3000]: " input_http_port
      [[ -n "${input_http_port}" ]] && http_port="${input_http_port}"
    else
      read -rp "Public domain FQDN (e.g. buzz.example.com): " domain
      read -rp "Caddy HTTP port [80]: " input_caddy_http
      [[ -n "${input_caddy_http}" ]] && caddy_http_port="${input_caddy_http}"
      read -rp "Caddy HTTPS port [443]: " input_caddy_https
      [[ -n "${input_caddy_https}" ]] && caddy_https_port="${input_caddy_https}"
      
      echo "WARNING: public-tls mode will bind host ports 80 and 443 and issue public Let's Encrypt TLS certificates."
      read -rp "Do you confirm public network exposure? (yes/no): " confirm_exp
      if [[ "${confirm_exp}" == "yes" || "${confirm_exp}" == "y" ]]; then
        accept_public_exposure=1
      fi
    fi
  fi

  # Validation
  if [[ -z "${owner_pubkey}" ]]; then
    die 2 "--owner-pubkey is required"
  fi

  if ! is_valid_hex64 "${owner_pubkey}"; then
    die 2 "Owner pubkey must be a 64-character hexadecimal string"
  fi

  if [[ "${mode}" != "local" && "${mode}" != "public-tls" ]]; then
    die 2 "Invalid mode: '${mode}'. Must be 'local' or 'public-tls'"
  fi

  if [[ "${mode}" == "public-tls" ]]; then
    if [[ -z "${domain}" ]]; then
      die 2 "--domain is required for public-tls mode"
    fi
    if [[ "${domain}" == "127.0.0.1" || "${domain}" == "localhost" || "${domain}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      die 2 "Invalid domain '${domain}': public-tls mode requires a fully qualified domain name (FQDN), not localhost/IP"
    fi
    if [[ ${accept_public_exposure} -eq 0 ]]; then
      die 4 "Public TLS mode requires --accept-public-exposure confirmation"
    fi
  fi

  # Derive stable secret values (or retain existing secrets if reconfiguring)
  local relay_priv_key=""
  local git_hmac_secret=""
  local postgres_pass=""
  local redis_pass=""
  local minio_access_key=""
  local minio_secret_key=""

  if [[ ${reconfigure} -eq 1 && -f "${env_file}" ]]; then
    parse_env_file "${env_file}"
    relay_priv_key="${PARSED_ENV[BUZZ_RELAY_PRIVATE_KEY]:-}"
    git_hmac_secret="${PARSED_ENV[BUZZ_GIT_HOOK_HMAC_SECRET]:-}"
    postgres_pass="${PARSED_ENV[POSTGRES_PASSWORD]:-}"
    redis_pass="${PARSED_ENV[REDIS_PASSWORD]:-}"
    minio_access_key="${PARSED_ENV[BUZZ_S3_ACCESS_KEY]:-}"
    minio_secret_key="${PARSED_ENV[BUZZ_S3_SECRET_KEY]:-}"
  fi

  [[ -z "${relay_priv_key}" ]] && relay_priv_key="$(generate_secret_hex)"
  [[ -z "${git_hmac_secret}" ]] && git_hmac_secret="$(generate_secret_hex)"
  [[ -z "${postgres_pass}" ]] && postgres_pass="$(generate_secret_hex)"
  [[ -z "${redis_pass}" ]] && redis_pass="$(generate_secret_hex)"
  [[ -z "${minio_access_key}" ]] && minio_access_key="$(generate_secret_hex)"
  [[ -z "${minio_secret_key}" ]] && minio_secret_key="$(generate_secret_hex)"

  # Derived environment variables according to mode
  local relay_url=""
  local media_base_url=""
  local media_domain=""
  local cors_origins=""
  local buzz_domain_val=""

  if [[ "${mode}" == "local" ]]; then
    buzz_domain_val="127.0.0.1"
    relay_url="ws://127.0.0.1:${http_port}"
    media_base_url="http://127.0.0.1:${http_port}/media"
    media_domain="127.0.0.1"
    cors_origins="http://127.0.0.1:${http_port},http://localhost:${http_port}"
  else
    buzz_domain_val="${domain}"
    relay_url="wss://${domain}"
    media_base_url="https://${domain}/media"
    media_domain="${domain}"
    cors_origins="https://${domain}"
  fi

  # Build .env content
  local env_content
  env_content=$(cat <<EOF
# Buzz Deploy Environment Configuration
# Generated at $(date -u +"%Y-%m-%dT%H:%M:%SZ")

BUZZ_IMAGE=ghcr.io/block/buzz@sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6
EXPOSURE_MODE=${mode}
BUZZ_HTTP_PORT=${http_port}
CADDY_HTTP_PORT=${caddy_http_port}
CADDY_HTTPS_PORT=${caddy_https_port}
BUZZ_DOMAIN=${buzz_domain_val}
RELAY_URL=${relay_url}
BUZZ_MEDIA_BASE_URL=${media_base_url}
BUZZ_MEDIA_SERVER_DOMAIN=${media_domain}
BUZZ_CORS_ORIGINS=${cors_origins}
BUZZ_REQUIRE_AUTH_TOKEN=true
BUZZ_REQUIRE_RELAY_MEMBERSHIP=true
BUZZ_AUTO_MIGRATE=false
BUZZ_GIT_CONFORMANCE_PROBE=true
RELAY_OWNER_PUBKEY=${owner_pubkey}
BUZZ_RELAY_PRIVATE_KEY=${relay_priv_key}
BUZZ_GIT_HOOK_HMAC_SECRET=${git_hmac_secret}
POSTGRES_USER=buzz
POSTGRES_DB=buzz
POSTGRES_PASSWORD=${postgres_pass}
REDIS_PASSWORD=${redis_pass}
BUZZ_S3_ACCESS_KEY=${minio_access_key}
BUZZ_S3_SECRET_KEY=${minio_secret_key}
BUZZ_S3_BUCKET=buzz-media
EOF
)

  # Build state metadata
  local state_content
  state_content=$(cat <<EOF
EXPOSURE_MODE=${mode}
INITIALIZED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
SCHEMA_VERSION=1
EOF
)

  atomic_write "${env_file}" "${env_content}"
  atomic_write "${state_file}" "${state_content}"

  log_info "Configuration successfully initialized at ${env_file} (mode 0600)"
  log_info "Mode: ${mode}"
  log_info "Owner Pubkey: ${owner_pubkey}"
  if [[ "${mode}" == "local" ]]; then
    log_info "Host Bind: 127.0.0.1:${http_port}"
  else
    log_info "Public Domain: ${domain} (Caddy HTTP:${caddy_http_port}, HTTPS:${caddy_https_port})"
  fi
  log_info "Secrets derived & securely saved (redacted in output)."
  log_info "Next steps: Run './buzz-deploy doctor --static' then './buzz-deploy up'."

  release_op_lock
}
