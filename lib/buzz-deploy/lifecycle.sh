#!/usr/bin/env bash
# lib/buzz-deploy/lifecycle.sh - Container lifecycle commands (up, down, restart, status, logs)

set -euo pipefail

run_up() {
  log_info "Starting Buzz deployment stack..."
  run_docker_compose up -d --wait
  log_info "Stack started successfully."
}

run_down() {
  log_info "Stopping Buzz deployment stack (preserving persistent volumes)..."
  # Crucial safety rule: NEVER add --volumes flag
  run_docker_compose down
  log_info "Stack stopped."
}

run_restart() {
  log_info "Restarting Buzz deployment stack..."
  run_docker_compose restart
  log_info "Stack restarted."
}

run_status() {
  run_docker_compose ps
}

run_logs() {
  local service=""
  local tail_count=""
  
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tail)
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
    run_docker_compose logs "${extra_args[@]}" "${service}"
  else
    run_docker_compose logs "${extra_args[@]}"
  fi
}
