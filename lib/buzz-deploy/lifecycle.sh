#!/usr/bin/env bash
# lib/buzz-deploy/lifecycle.sh - Container lifecycle commands (up, down, restart, status, logs, migrate)

set -euo pipefail

validate_and_record_active_lock_on_up() {
  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if [[ ! -f "${repo_lock}" ]]; then
    die 4 "Repository lock file missing: ${repo_lock}"
  fi

  ensure_state_dir

  if [[ ! -f "${active_lock}" ]]; then
    local lock_content
    lock_content="$(cat "${repo_lock}")"
    atomic_write "${active_lock}" "${lock_content}"
    log_info "Recorded initial active deployment lock (.buzz-deploy/active-lock.json)."
  else
    local check_match=0
    python3 - "${repo_lock}" "${active_lock}" << 'EOF' || check_match=$?
import json, sys

repo_path = sys.argv[1]
active_path = sys.argv[2]

try:
    with open(repo_path) as f:
        repo = json.load(f)
    with open(active_path) as f:
        active = json.load(f)
except Exception:
    sys.exit(1)

if repo.get("schema") != 1 or active.get("schema") != 1:
    sys.exit(1)

if repo != active:
    sys.exit(2)

sys.exit(0)
EOF

    if [[ ${check_match} -eq 1 ]]; then
      die 4 "Active deployment lock (.buzz-deploy/active-lock.json) is corrupt or invalid."
    elif [[ ${check_match} -eq 2 ]]; then
      die 4 "Active deployment lock (.buzz-deploy/active-lock.json) diverges from repository lock (deploy/upstream.lock.json). Ordinary 'up' refused. Run './buzz-deploy upgrade apply' to perform a managed upgrade."
    fi
  fi
}

run_up() {
  acquire_op_lock
  validate_and_record_active_lock_on_up
  log_info "Starting Buzz deployment stack..."
  run_docker_compose up -d --wait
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
  validate_and_record_active_lock_on_up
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
