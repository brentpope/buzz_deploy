#!/usr/bin/env bash
# lib/buzz-deploy/lifecycle.sh - Container lifecycle commands (up, down, restart, status, logs, migrate)

set -euo pipefail

record_active_provenance_if_missing() {
  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if [[ ! -f "${active_lock}" && -f "${repo_lock}" ]]; then
    ensure_state_dir
    local lock_content
    lock_content="$(cat "${repo_lock}")"
    atomic_write "${active_lock}" "${lock_content}"
    log_info "Recorded initial active deployment lock (.buzz-deploy/active-lock.json)."
  fi
}

run_up() {
  acquire_op_lock
  log_info "Starting Buzz deployment stack..."
  run_docker_compose up -d --wait
  record_active_provenance_if_missing
  log_info "Stack started successfully."
  release_op_lock
}

run_down() {
  acquire_op_lock
  log_info "Stopping Buzz deployment stack (preserving persistent volumes)..."
  # Crucial safety rule: NEVER add --volumes flag
  run_docker_compose down
  log_info "Stack stopped."
  release_op_lock
}

run_restart() {
  acquire_op_lock
  log_info "Reconciling and restarting Buzz deployment stack..."
  run_docker_compose up -d --wait --force-recreate --remove-orphans
  log_info "Stack reconciled and restarted."
  release_op_lock
}

run_status() {
  run_docker_compose ps
}

run_migrate() {
  acquire_op_lock
  log_info "Running database migrations..."
  run_docker_compose exec -T relay /usr/local/bin/buzz-admin migrate
  log_info "Migrations applied successfully."
  release_op_lock
}

run_logs() {
  local service=""
  local tail_count=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tail)
        [[ $# -lt 2 ]] && die 2 "--tail requires a count argument"
        tail_count="$2"
        shift 2
        ;;
      *)
        service="$1"
        shift
        ;;
    esac
  done

  local extra_args=()
  if [[ -n "${tail_count}" ]]; then
    extra_args+=("--tail" "${tail_count}")
  fi

  if [[ -n "${service}" ]]; then
    run_docker_compose logs "${extra_args[@]}" "${service}" | redact_secrets
  else
    run_docker_compose logs "${extra_args[@]}" | redact_secrets
  fi
}
