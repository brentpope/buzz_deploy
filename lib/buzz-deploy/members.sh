#!/usr/bin/env bash
# lib/buzz-deploy/members.sh - Upstream buzz-admin relay membership management

set -euo pipefail

# Validate Nostr pubkey format (64-character hex OR bech32 npub1...)
is_valid_pubkey_format() {
  local pk="$1"
  if [[ "${pk}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    return 0
  fi
  # Bech32 npub validation: npub1 + 58 bech32 characters (no 1,b,i,o)
  if [[ "${pk}" =~ ^npub1[023456789acdefghjklmnpqrstuvwxyz]{58}$ ]]; then
    return 0
  fi
  return 1
}

# Same-second collision guard helper
guard_same_second_collision() {
  ensure_state_dir
  local last_time_file="${STATE_DIR}/last_member_op_timestamp"
  local now
  now="$(date +%s)"
  if [[ -f "${last_time_file}" ]]; then
    local last_time
    last_time="$(cat "${last_time_file}" 2>/dev/null || echo "0")"
    if [[ "${now}" -eq "${last_time}" ]]; then
      sleep 1
      now="$(date +%s)"
    fi
  fi
  printf "%s" "${now}" > "${last_time_file}"
}

run_members() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy members <add|remove|list> [args]"
  fi

  local action="$1"
  shift

  case "${action}" in
    add)
      run_members_add "$@"
      ;;
    remove)
      run_members_remove "$@"
      ;;
    list)
      run_members_list "$@"
      ;;
    *)
      die 2 "Unknown members action: ${action}"
      ;;
  esac
}

run_members_add() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy members add <npub-or-hex> [--role member|admin]"
  fi

  local pubkey="$1"
  shift
  local role="member"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --role)
        [[ $# -lt 2 ]] && die 2 "--role requires a value ('member' or 'admin')"
        role="$2"
        shift 2
        ;;
      *)
        die 2 "Unknown option: $1"
        ;;
    esac
  done

  if ! is_valid_pubkey_format "${pubkey}"; then
    die 2 "Invalid public key format: '${pubkey}'. Must be a 64-hex string or valid npub1... bech32 key."
  fi

  if [[ "${role}" != "member" && "${role}" != "admin" ]]; then
    die 2 "Invalid role '${role}'. Must be 'member' or 'admin'"
  fi

  acquire_op_lock
  require_stable_active_deployment "members-add"
  guard_same_second_collision
  log_info "Adding member ${pubkey} with role ${role}..."
  run_docker_compose exec -T relay /usr/local/bin/buzz-admin add-member --pubkey "${pubkey}" --role "${role}"
  log_info "Member added successfully."
  release_op_lock
}

run_members_remove() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy members remove <npub-or-hex>"
  fi

  local pubkey="$1"
  shift

  if ! is_valid_pubkey_format "${pubkey}"; then
    die 2 "Invalid public key format: '${pubkey}'. Must be a 64-hex string or valid npub1... bech32 key."
  fi

  acquire_op_lock
  require_stable_active_deployment "members-remove"
  guard_same_second_collision
  log_info "Removing member ${pubkey}..."
  run_docker_compose exec -T relay /usr/local/bin/buzz-admin remove-member --pubkey "${pubkey}"
  log_info "Member removed successfully."
  release_op_lock
}

run_members_list() {
  run_docker_compose exec -T relay /usr/local/bin/buzz-admin list-members
}
