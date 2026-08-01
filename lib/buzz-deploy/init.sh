#!/usr/bin/env bash
# lib/buzz-deploy/init.sh - Safe initialization and interactive/non-interactive onboarding

set -euo pipefail

run_init() {
  local non_interactive=0
  local mode="local"
  local owner_pubkey=""
  local generate_owner_key=0
  local http_port="3000"
  local caddy_http_port="80"
  local caddy_https_port="443"
  local domain=""
  local accept_public_exposure=0
  local confirm_local_transition=0
  local reconfigure=0
  local original_mode=""

  # Check if reconfigure is passed anywhere in args before loading existing config
  for arg in "$@"; do
    if [[ "${arg}" == "--reconfigure" ]]; then
      reconfigure=1
      break
    fi
  done

  local env_file="${REPO_ROOT}/deploy/compose/.env"
  local state_file="${STATE_DIR}/state.env"
  local reconfigure_journal="${STATE_DIR}/reconfigure-in-progress.json"
  local old_env_content=""
  local old_state_content=""

  # Load existing config if reconfiguring
  if [[ ${reconfigure} -eq 1 && -f "${env_file}" ]]; then
    parse_env_file "${env_file}"
    mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
    original_mode="${mode}"
    owner_pubkey="${PARSED_ENV[RELAY_OWNER_PUBKEY]:-}"
    http_port="${PARSED_ENV[BUZZ_HTTP_PORT]:-3000}"
    caddy_http_port="${PARSED_ENV[CADDY_HTTP_PORT]:-80}"
    caddy_https_port="${PARSED_ENV[CADDY_HTTPS_PORT]:-443}"
    domain="${PARSED_ENV[BUZZ_DOMAIN]:-}"
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --non-interactive)
        non_interactive=1
        shift
        ;;
      --mode)
        [[ $# -lt 2 ]] && die 2 "--mode requires a value"
        mode="$2"
        shift 2
        ;;
      --owner-pubkey)
        [[ $# -lt 2 ]] && die 2 "--owner-pubkey requires a value"
        owner_pubkey="$2"
        shift 2
        ;;
      --generate-owner-key)
        generate_owner_key=1
        shift
        ;;
      --http-port)
        [[ $# -lt 2 ]] && die 2 "--http-port requires a value"
        http_port="$2"
        shift 2
        ;;
      --caddy-http-port)
        [[ $# -lt 2 ]] && die 2 "--caddy-http-port requires a value"
        caddy_http_port="$2"
        shift 2
        ;;
      --caddy-https-port)
        [[ $# -lt 2 ]] && die 2 "--caddy-https-port requires a value"
        caddy_https_port="$2"
        shift 2
        ;;
      --domain)
        [[ $# -lt 2 ]] && die 2 "--domain requires a value"
        domain="$2"
        shift 2
        ;;
      --accept-public-exposure)
        accept_public_exposure=1
        shift
        ;;
      --confirm-local-transition)
        confirm_local_transition=1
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

  # Non-interactive mode requires exactly one owner source: pubkey or generate
  if [[ ${non_interactive} -eq 1 ]]; then
    if [[ -n "${owner_pubkey}" && ${generate_owner_key} -eq 1 ]]; then
      die 2 "Cannot specify both --owner-pubkey and --generate-owner-key"
    fi
    if [[ -z "${owner_pubkey}" && ${generate_owner_key} -eq 0 ]]; then
      die 2 "Non-interactive init requires either --owner-pubkey or --generate-owner-key"
    fi
  fi

  acquire_op_lock

  if [[ ${reconfigure} -eq 1 ]]; then
    require_stable_active_deployment "reconfigure"
    old_env_content="$(cat "${env_file}")"
    old_state_content="$(cat "${state_file}")"
  fi

  if [[ -f "${env_file}" && ${reconfigure} -eq 0 ]]; then
    die 4 "Configuration file ${env_file} already exists. Use 'buzz-deploy reconfigure' to update settings."
  fi

  # Interactive prompt if interactive
  if [[ ${non_interactive} -eq 0 && -t 0 ]]; then
    echo "=== Buzz Deploy Interactive Onboarding ==="
    echo "This wizard will configure your single-host Block Buzz deployment."
    echo ""

    if [[ -z "${owner_pubkey}" ]]; then
      echo "Nostr owner key:"
      echo "  1) Generate a new keypair (default)"
      echo "  2) Import an existing 64-hex public key"
      read -rp "Choice [1]: " key_choice
      if [[ "${key_choice}" == "2" ]]; then
        read -rp "Enter your 64-hex Nostr owner public key: " owner_pubkey
      else
        generate_owner_key=1
      fi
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
      read -rp "Local HTTP port [${http_port}]: " input_http_port
      [[ -n "${input_http_port}" ]] && http_port="${input_http_port}"
    else
      read -rp "Public domain FQDN (e.g. buzz.example.com): " domain_input
      [[ -n "${domain_input}" ]] && domain="${domain_input}"
      read -rp "Caddy HTTP port [${caddy_http_port}]: " input_caddy_http
      [[ -n "${input_caddy_http}" ]] && caddy_http_port="${input_caddy_http}"
      read -rp "Caddy HTTPS port [${caddy_https_port}]: " input_caddy_https
      [[ -n "${input_caddy_https}" ]] && caddy_https_port="${input_caddy_https}"

      echo "WARNING: public-tls mode will bind host ports and issue public Let's Encrypt TLS certificates."
      read -rp "Do you confirm public network exposure? (yes/no): " confirm_exp
      if [[ "${confirm_exp}" == "yes" || "${confirm_exp}" == "y" ]]; then
        accept_public_exposure=1
      fi
    fi
  fi

  # Generate owner keypair if requested
  if [[ ${generate_owner_key} -eq 1 ]]; then
    local keypair
    keypair="$(generate_nostr_owner_keypair)" || die 4 "Failed to generate Nostr owner keypair"
    local priv_scalar="${keypair%%:*}"
    local pub_key="${keypair#*:}"

    local owner_key_file="${STATE_DIR}/owner-key.hex"
    if [[ -f "${owner_key_file}" ]]; then
      die 4 "Owner key file already exists at ${owner_key_file}"
    fi

    mkdir -p "${STATE_DIR}"

    local old_umask
    old_umask="$(umask)"
    umask 077

    local tmp_file
    tmp_file="$(mktemp "${STATE_DIR}/.tmp.XXXXXX")" || {
      umask "${old_umask}"
      die 4 "Failed to create temporary file for owner key"
    }

    cleanup_owner_tmp() { rm -f "${tmp_file}"; }

    chmod 0600 "${tmp_file}" || { cleanup_owner_tmp; umask "${old_umask}"; die 4 "Failed to set permissions on temporary owner key file"; }
    printf "%s\n" "${priv_scalar}" > "${tmp_file}" || { cleanup_owner_tmp; umask "${old_umask}"; die 4 "Failed to write owner key to temporary file"; }
    mv "${tmp_file}" "${owner_key_file}" || { cleanup_owner_tmp; umask "${old_umask}"; die 4 "Failed to atomically move owner key into place"; }

    umask "${old_umask}"

    owner_pubkey="${pub_key}"

    echo "${owner_pubkey}"
    echo "Owner key recovery file: ${owner_key_file}"
  fi

  # Validation
  if [[ -z "${owner_pubkey}" ]]; then
    die 2 "An owner public key is required (provide --owner-pubkey or --generate-owner-key)"
  fi

  if ! is_valid_hex64 "${owner_pubkey}"; then
    die 2 "Owner pubkey must be a 64-character hexadecimal string"
  fi

  if [[ "${mode}" != "local" && "${mode}" != "public-tls" ]]; then
    die 2 "Invalid mode: '${mode}'. Must be 'local' or 'public-tls'"
  fi

  # Port integer checks
  for p_val in "${http_port}" "${caddy_http_port}" "${caddy_https_port}"; do
    if ! [[ "${p_val}" =~ ^[0-9]+$ ]] || [[ "${p_val}" -lt 1 || "${p_val}" -gt 65535 ]]; then
      die 2 "Invalid port '${p_val}': must be an integer between 1 and 65535"
    fi
  done

  if [[ "${mode}" == "public-tls" ]]; then
    if [[ -z "${domain}" ]]; then
      die 2 "--domain is required for public-tls mode"
    fi
    if [[ "${domain}" == "127.0.0.1" || "${domain}" == "localhost" || "${domain}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      die 2 "Invalid domain '${domain}': public-tls mode requires a fully qualified domain name (FQDN), not localhost/IP"
    fi
    if ! [[ "${domain}" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
      die 2 "Invalid domain '${domain}': must be a valid FQDN"
    fi
    if [[ ${accept_public_exposure} -eq 0 ]]; then
      die 4 "Public TLS mode requires --accept-public-exposure confirmation"
    fi
  fi
  if [[ ${reconfigure} -eq 1 && "${original_mode}" == "public-tls" && "${mode}" == "local" ]]; then
    if [[ ${confirm_local_transition} -ne 1 ]]; then
      die 4 "Public-to-local reconfiguration requires --confirm-local-transition."
    fi
  elif [[ ${confirm_local_transition} -eq 1 ]]; then
    die 2 "--confirm-local-transition is valid only when reconfiguring public-tls to local mode."
  fi

  # Derive stable secret values (retain existing secrets if reconfiguring)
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

  # Derived environment variables according to mode and custom ports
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
    if [[ "${caddy_https_port}" == "443" ]]; then
      relay_url="wss://${domain}"
      media_base_url="https://${domain}/media"
      cors_origins="https://${domain}"
    else
      relay_url="wss://${domain}:${caddy_https_port}"
      media_base_url="https://${domain}:${caddy_https_port}/media"
      cors_origins="https://${domain}:${caddy_https_port}"
    fi
    media_domain="${domain}"
  fi

  local buzz_image_val=""
  buzz_image_val="$(python3 - "${REPO_ROOT}/deploy/upstream.lock.json" << 'EOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(d.get("images", {}).get("relay", {}).get("runtime", ""))
EOF
)"
  if [[ -z "${buzz_image_val}" ]]; then
    die 4 "Failed to read relay runtime image digest from deploy/upstream.lock.json"
  fi

  # Build .env content (BUZZ_AUTO_MIGRATE=true on fresh init so stack migrates on startup)
  local env_content
  env_content=$(cat <<EOF
# Buzz Deploy Environment Configuration
# Generated at $(date -u +"%Y-%m-%dT%H:%M:%SZ")

BUZZ_IMAGE=${buzz_image_val}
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
BUZZ_AUTO_MIGRATE=true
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
  local public_accepted="false"
  [[ "${mode}" == "public-tls" ]] && public_accepted="true"

  local state_content
  state_content=$(cat <<EOF
EXPOSURE_MODE=${mode}
PUBLIC_EXPOSURE_ACCEPTED=${public_accepted}
INITIALIZED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
SCHEMA_VERSION=2
PROJECT_NAME=${PROJECT_NAME:-buzz-prod}
EOF
)

  local reconfigure_transition_started=0
  local reconfigure_complete=0
  if [[ ${reconfigure} -eq 1 ]]; then
    local reconfigure_record
    reconfigure_record="$(python3 - "${original_mode}" "${mode}" "${PROJECT_NAME:-buzz-prod}" <<'EOF'
import datetime, json, sys
print(json.dumps({
    "schema": "buzz-deploy-reconfigure-transaction/v1",
    "phase": "APPLYING",
    "original_mode": sys.argv[1],
    "target_mode": sys.argv[2],
    "project_name": sys.argv[3],
    "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}, sort_keys=True))
EOF
)"
    atomic_write "${reconfigure_journal}" "${reconfigure_record}"
    reconfigure_transition_started=1

    rollback_reconfigure() {
      local original_status=$?
      local rollback_status=0
      trap - EXIT
      if [[ ${reconfigure_transition_started:-0} -eq 1 && ${reconfigure_complete:-0} -eq 0 ]]; then
        log_err "Reconfigure did not converge; restoring the prior configuration and topology."
        atomic_write "${env_file}" "${old_env_content}" || rollback_status=1
        atomic_write "${state_file}" "${old_state_content}" || rollback_status=1
        if [[ ${rollback_status} -eq 0 ]]; then
          if ! run_docker_compose up -d --wait --force-recreate --remove-orphans; then
            rollback_status=1
          elif ! record_active_runtime_bundle "${STATE_DIR}/active-lock.json"; then
            rollback_status=1
          fi
        fi
        if [[ ${rollback_status} -eq 0 ]]; then
          rm -f -- "${reconfigure_journal}" || rollback_status=1
        else
          log_err "CRITICAL: Reconfigure rollback failed; transition journal preserved."
        fi
      fi
      if [[ ${original_status} -ne 0 ]]; then
        exit "${original_status}"
      fi
      exit "${rollback_status}"
    }
    trap rollback_reconfigure EXIT
  fi

  atomic_write "${env_file}" "${env_content}"
  atomic_write "${state_file}" "${state_content}"

  if [[ ${reconfigure} -eq 1 ]]; then
    if ! run_docker_compose up -d --wait --force-recreate --remove-orphans; then
      die 4 "Reconfigured topology failed readiness; rolling back the prior configuration."
    fi
    record_active_runtime_bundle "${STATE_DIR}/active-lock.json"
    rm -f -- "${reconfigure_journal}" || die 4 "Reconfigure converged but transition journal cleanup failed."
    reconfigure_complete=1
    trap - EXIT
  fi

  log_info "Configuration successfully initialized at ${env_file} (mode 0600)"
  log_info "Mode: ${mode}"
  log_info "Owner Pubkey: ${owner_pubkey}"
  if [[ "${mode}" == "local" ]]; then
    log_info "Host Bind: 127.0.0.1:${http_port}"
  else
    log_info "Public Domain: ${domain} (Caddy HTTP:${caddy_http_port}, HTTPS:${caddy_https_port})"
  fi
  log_info "Secrets derived & securely saved (redacted in output)."
  if [[ ${reconfigure} -eq 1 ]]; then
    log_info "Reconfigured topology reconciled and passed readiness."
  else
    log_info "Next steps: Run './buzz-deploy doctor --static' then './buzz-deploy up'."
  fi

  release_op_lock
}
