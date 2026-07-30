#!/usr/bin/env bash
# lib/buzz-deploy/members.sh - Upstream buzz-admin relay membership management

set -euo pipefail

# Validate Nostr pubkey format (64-character hex OR bech32 npub1...)
is_valid_pubkey_format() {
  local pk="$1"
  if [[ "${pk}" =~ ^[0-9a-fA-F]{64}$ ]] || [[ "${pk}" =~ ^npub1[0-9a-z]{58}$ ]]; then
    return 0
  fi
  return 1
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
        role="$2"
        shift 2
        ;;
      *)
        die 2 "Unknown option: $1"
        ;;
    esac
  done

  if ! is_valid_pubkey_format "${pubkey}"; then
    die 2 "Invalid public key format: '${pubkey}'. Must be 64-hex string or npub..."
  fi

  if [[ "${role}" != "member" && "${role}" != "admin" ]]; then
    die 2 "Invalid role '${role}'. Must be 'member' or 'admin'"
  fi

  acquire_op_lock
  log_info "Adding member ${pubkey} with role ${role}..."
  run_docker_compose exec -T relay buzz-admin member add "${pubkey}" --role "${role}"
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
    die 2 "Invalid public key format: '${pubkey}'. Must be 64-hex string or npub..."
  fi

  acquire_op_lock
  log_info "Removing member ${pubkey}..."
  run_docker_compose exec -T relay buzz-admin member remove "${pubkey}"
  log_info "Member removed successfully."
  release_op_lock
}

run_members_list() {
  run_docker_compose exec -T relay buzz-admin member list
}
