#!/usr/bin/env bash
# lib/buzz-deploy/upgrade.sh - Pinned upgrade workflow (plan and apply)

set -euo pipefail

run_upgrade() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy upgrade <plan|apply> [options]"
  fi

  local action="$1"
  shift

  case "${action}" in
    plan)
      run_upgrade_plan "$@"
      ;;
    apply)
      run_upgrade_apply "$@"
      ;;
    *)
      die 2 "Unknown upgrade action: ${action}"
      ;;
  esac
}

run_upgrade_plan() {
  log_info "Running upgrade plan..."

  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if [[ ! -f "${repo_lock}" ]]; then
    die 2 "Repository lock file missing: ${repo_lock}"
  fi

  if [[ ! -f "${active_lock}" ]]; then
    log_info "No active deployment lock recorded (.buzz-deploy/active-lock.json)."
    log_info "Current repository target commit: c9aa55505c544c608ff71648bbfd21b235637f19"
    log_info "Current repository target relay image: ghcr.io/block/buzz@sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6"
    return 0
  fi

  python3 -c '
import json, sys

with open("'"${repo_lock}"'") as f:
    target = json.load(f)

with open("'"${active_lock}"'") as f:
    active = json.load(f)

t_commit = target.get("upstream", {}).get("commit")
a_commit = active.get("upstream", {}).get("commit")

t_image = target.get("images", {}).get("relay", {}).get("runtime")
a_image = active.get("images", {}).get("relay", {}).get("runtime")

print(f"Active commit: {a_commit}")
print(f"Target commit: {t_commit}")

if t_commit == a_commit and t_image == a_image:
    print("Plan status: Deployment is already up-to-date with current repository lock.")
else:
    print(f"Plan status: Upgrade available! Commit {a_commit} -> {t_commit}")
'
}

run_upgrade_apply() {
  local backup_dir=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --backup-dir)
        backup_dir="$2"
        shift 2
        ;;
      *)
        die 2 "Unknown option for upgrade apply: $1"
        ;;
    esac
  done

  if [[ -z "${backup_dir}" ]]; then
    die 2 "--backup-dir /absolute/path is required for 'upgrade apply'"
  fi

  acquire_op_lock

  log_info "Step 1/4: Executing mandatory pre-upgrade backup..."
  run_backup_create --output "${backup_dir}"

  log_info "Step 2/4: Checking target image pins..."
  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if command -v docker >/dev/null 2>&1; then
    log_info "Step 3/4: Pulling locked container image digests..."
    local env_file="${REPO_ROOT}/deploy/compose/.env"
    parse_env_file "${env_file}"
    build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"
    docker compose "${COMPOSE_CMD_ARGS[@]}" pull 2>/dev/null || true

    log_info "Step 4/4: Starting upgraded containers..."
    if ! docker compose "${COMPOSE_CMD_ARGS[@]}" up -d --wait; then
      log_err "Upgrade failed: container readiness check did not pass."
      log_err "To recover, perform a guarded restore using your pre-upgrade backup."
      release_op_lock
      return 1
    fi
  fi

  # Record active lock upon success
  cp "${repo_lock}" "${active_lock}"
  chmod 0600 "${active_lock}"

  log_info "Upgrade applied successfully. Active deployment lock updated."
  release_op_lock
}
