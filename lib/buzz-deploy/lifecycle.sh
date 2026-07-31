#!/usr/bin/env bash
# lib/buzz-deploy/lifecycle.sh - Container lifecycle commands (up, down, restart, status, logs, migrate)

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=lib/buzz-deploy/compose.sh
source "${SCRIPT_DIR}/compose.sh"

check_journals_exist() {
  ensure_state_dir
  if [[ -f "${STATE_DIR}/restore-in-progress.json" ]]; then
    die 4 "Restore operation is currently in progress or in failed state. Resolve restore journal ${STATE_DIR}/restore-in-progress.json before running lifecycle commands."
  fi
  if [[ -f "${STATE_DIR}/upgrade-in-progress.json" ]]; then
    die 4 "Upgrade operation is currently in progress or in failed state. Resolve upgrade journal ${STATE_DIR}/upgrade-in-progress.json before running lifecycle commands."
  fi
}

validate_active_lock_before_up() {
  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if [[ ! -f "${repo_lock}" ]]; then
    die 4 "Repository lock file missing: ${repo_lock}"
  fi

  ensure_state_dir
  check_journals_exist

  if [[ ! -f "${active_lock}" ]]; then
    # Check if managed resources already exist on Docker host
    local project_containers project_volumes
    project_containers="$(docker ps -a -q --filter "label=com.docker.compose.project=${PROJECT_NAME:-buzz-prod}" 2>/dev/null || true)"
    project_volumes="$(docker volume ls -q --filter "label=com.docker.compose.project=${PROJECT_NAME:-buzz-prod}" 2>/dev/null || true)"

    if [[ -n "${project_containers}" || -n "${project_volumes}" ]]; then
      die 4 "No active deployment lock found at ${active_lock}, but managed Docker resources already exist for project '${PROJECT_NAME:-buzz-prod}'. Implicit adoption refused."
    fi

    # Initial up required
    return 1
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

if repo.get("schema") != 2 or active.get("schema") != 2:
    sys.exit(1)

if repo != active:
    sys.exit(2)

sys.exit(0)
EOF

    if [[ ${check_match} -eq 1 ]]; then
      die 4 "Active deployment lock (${active_lock}) is corrupt or invalid."
    elif [[ ${check_match} -eq 2 ]]; then
      die 4 "Active deployment lock (${active_lock}) diverges from repository lock (${repo_lock}). Ordinary 'up' refused. Run './buzz-deploy upgrade apply' to perform a managed upgrade."
    fi

    return 0
  fi
}

run_up() {
  acquire_op_lock
  local is_initial=0
  validate_active_lock_before_up || is_initial=1

  log_info "Starting Buzz deployment stack..."
  if ! run_docker_compose up -d --wait; then
    if [[ ${is_initial} -eq 1 ]]; then
      rm -f "${STATE_DIR}/active-lock.json" 2>/dev/null || true
    fi
    die 4 "Failed to start stack or pass container readiness checks."
  fi

  if [[ ${is_initial} -eq 1 ]]; then
    local lock_content
    lock_content="$(cat "${REPO_ROOT}/deploy/upstream.lock.json")"
    atomic_write "${STATE_DIR}/active-lock.json" "${lock_content}"
    log_info "Recorded initial active deployment lock (.buzz-deploy/active-lock.json) after successful readiness."
  fi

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
  validate_active_lock_before_up || true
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
