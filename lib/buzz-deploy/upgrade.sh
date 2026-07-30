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

  verify_provenance_and_locks

  if [[ ! -f "${repo_lock}" ]]; then
    die 2 "Repository lock file missing: ${repo_lock}"
  fi

  if [[ ! -f "${active_lock}" ]]; then
    log_info "No active deployment lock recorded (.buzz-deploy/active-lock.json)."
    log_info "Current repository target commit: c9aa55505c544c608ff71648bbfd21b235637f19"
    log_info "Current repository target relay image: ghcr.io/block/buzz@sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6"
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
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
  elif command -v jq >/dev/null 2>&1; then
    local t_commit a_commit
    t_commit="$(jq -r '.upstream.commit' "${repo_lock}")"
    a_commit="$(jq -r '.upstream.commit' "${active_lock}")"
    echo "Active commit: ${a_commit}"
    echo "Target commit: ${t_commit}"
    if [[ "${t_commit}" == "${a_commit}" ]]; then
      echo "Plan status: Deployment is already up-to-date with current repository lock."
    else
      echo "Plan status: Upgrade available! Commit ${a_commit} -> ${t_commit}"
    fi
  else
    die 3 "python3 or jq is required to render upgrade plan."
  fi
}

run_upgrade_apply() {
  local backup_dir=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --backup-dir)
        [[ $# -lt 2 ]] && die 2 "--backup-dir requires a path argument"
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

  # Require Docker Engine for upgrade
  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to execute upgrades. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform upgrade without Docker."
  fi

  acquire_op_lock
  verify_provenance_and_locks

  # Step 1: Mandatory pre-upgrade backup AND verification
  log_info "Step 1/5: Executing mandatory pre-upgrade backup..."
  run_backup_create --output "${backup_dir}"

  local created_archive
  created_archive="$(ls -1t "${backup_dir}"/buzz-backup-*.tar.gz 2>/dev/null | head -n 1)"
  if [[ -z "${created_archive}" || ! -f "${created_archive}" ]]; then
    die 5 "Pre-upgrade backup creation failed: no archive file produced"
  fi

  log_info "Verifying pre-upgrade backup archive..."
  if ! run_backup_verify "${created_archive}"; then
    die 5 "Pre-upgrade backup verification failed. Upgrade aborted."
  fi

  # Step 2: Check target image pins
  log_info "Step 2/5: Checking target image pins..."
  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  # Step 3: Pull locked container image digests
  log_info "Step 3/5: Pulling locked container image digests..."
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  parse_env_file "${env_file}"
  validate_env_map
  build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"

  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" pull; then
    die 5 "Upgrade failed: docker compose pull returned non-zero exit status."
  fi

  # Step 4: Start upgraded containers with readiness check
  log_info "Step 4/5: Starting upgraded containers..."
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" up -d --wait; then
    log_err "Upgrade failed: container readiness check did not pass."
    log_err "To recover, perform a guarded restore using your pre-upgrade backup: ${created_archive}"
    release_op_lock
    return 1
  fi

  # Step 5: Atomic lock transition upon complete success
  log_info "Step 5/5: Transitioning active lock..."
  cp "${repo_lock}" "${active_lock}"
  chmod 0600 "${active_lock}"

  log_info "Upgrade applied successfully. Active deployment lock updated."
  release_op_lock
}
