#!/usr/bin/env bash
# Shared exact-label cleanup for disposable Docker integration projects.

set -euo pipefail

assert_disposable_project_name() {
  local project_name="$1"
  if [[ ! "${project_name}" =~ ^buzz-disp-[a-z0-9_-]+$ ]]; then
    echo "FAIL: Refusing Docker test operation for non-disposable project '${project_name}'." >&2
    return 1
  fi
}

project_resource_ids() {
  local project_name="$1"
  local resource_kind="$2"
  local label_filter="label=com.docker.compose.project=${project_name}"

  case "${resource_kind}" in
    containers)
      docker ps -a -q --filter "${label_filter}"
      ;;
    volumes)
      docker volume ls -q --filter "${label_filter}"
      ;;
    networks)
      docker network ls -q --filter "${label_filter}"
      ;;
    *)
      echo "FAIL: Unknown Docker resource kind '${resource_kind}'." >&2
      return 1
      ;;
  esac
}

remove_exact_project_resources() {
  local project_name="$1"
  local resource_kind="$2"
  local resource_ids
  local removal_status=0

  if ! resource_ids="$(project_resource_ids "${project_name}" "${resource_kind}")"; then
    echo "FAIL: Could not query ${resource_kind} for exact project label '${project_name}'." >&2
    return 1
  fi

  [[ -z "${resource_ids}" ]] && return 0

  echo "[CLEANUP] Removing labeled ${resource_kind} for ${project_name}: ${resource_ids//$'\n'/ }" >&2
  case "${resource_kind}" in
    containers)
      while IFS= read -r resource_id; do
        if [[ -n "${resource_id}" ]] && ! docker rm -f "${resource_id}"; then
          echo "FAIL: Could not remove labeled container '${resource_id}' for '${project_name}'." >&2
          removal_status=1
        fi
      done <<< "${resource_ids}"
      ;;
    volumes)
      while IFS= read -r resource_id; do
        if [[ -n "${resource_id}" ]] && ! docker volume rm "${resource_id}"; then
          echo "FAIL: Could not remove labeled volume '${resource_id}' for '${project_name}'." >&2
          removal_status=1
        fi
      done <<< "${resource_ids}"
      ;;
    networks)
      while IFS= read -r resource_id; do
        if [[ -n "${resource_id}" ]] && ! docker network rm "${resource_id}"; then
          echo "FAIL: Could not remove labeled network '${resource_id}' for '${project_name}'." >&2
          removal_status=1
        fi
      done <<< "${resource_ids}"
      ;;
  esac

  return "${removal_status}"
}

assert_no_exact_project_resources() {
  local project_name="$1"
  local resource_kind resource_ids
  local found=0

  for resource_kind in containers volumes networks; do
    if ! resource_ids="$(project_resource_ids "${project_name}" "${resource_kind}")"; then
      echo "FAIL: Could not query ${resource_kind} for exact project label '${project_name}'." >&2
      return 1
    fi
    if [[ -n "${resource_ids}" ]]; then
      echo "FAIL: Residual ${resource_kind} remain for exact project label '${project_name}': ${resource_ids//$'\n'/ }" >&2
      found=1
    fi
  done

  [[ ${found} -eq 0 ]]
}

resolve_single_project_resource() {
  local project_name="$1"
  local resource_kind="$2"
  local buzz_label="$3"
  local resource_ids

  assert_disposable_project_name "${project_name}" || return 1
  case "${resource_kind}" in
    volumes)
      resource_ids="$(docker volume ls -q \
        --filter "label=com.docker.compose.project=${project_name}" \
        --filter "label=com.buzz.volume=${buzz_label}")"
      ;;
    networks)
      resource_ids="$(docker network ls -q \
        --filter "label=com.docker.compose.project=${project_name}" \
        --filter "label=com.buzz.network=${buzz_label}")"
      ;;
    *)
      echo "FAIL: Unsupported labeled resource kind '${resource_kind}'." >&2
      return 1
      ;;
  esac

  if [[ -z "${resource_ids}" || "${resource_ids}" == *$'\n'* ]]; then
    echo "FAIL: Expected exactly one ${resource_kind} resource for project '${project_name}' and Buzz label '${buzz_label}', got '${resource_ids//$'\n'/ }'." >&2
    return 1
  fi
  if [[ "${resource_kind}" == "networks" ]]; then
    docker network inspect --format '{{.Name}}' "${resource_ids}"
  else
    printf '%s\n' "${resource_ids}"
  fi
}

run_test_minio_client() {
  local platform="$1"
  local network_id="$2"
  local host_dir="$3"
  local mount_mode="$4"
  local image="$5"
  local env_file="$6"
  local operation="$7"
  local project_name="$8"
  local host_uid host_gid
  host_uid="$(id -u)"
  host_gid="$(id -g)"

  if [[ "${operation}" != "minio-backup" && "${operation}" != "minio-restore" ]]; then
    echo "FAIL: Invalid test MinIO operation '${operation}'." >&2
    return 1
  fi
  local credential_dir credential_file installation_root entrypoint
  credential_dir="$(mktemp -d /tmp/buzz-test-minio-credentials.XXXXXX)"
  chmod 0700 "${credential_dir}"
  credential_file="${credential_dir}/minio"
  printf '%s\n%s\n%s\n' \
    "$(sed -n 's/^BUZZ_S3_ACCESS_KEY=//p' "${env_file}")" \
    "$(sed -n 's/^BUZZ_S3_SECRET_KEY=//p' "${env_file}")" \
    "$(sed -n 's/^BUZZ_S3_BUCKET=//p' "${env_file}")" > "${credential_file}"
  chmod 0400 "${credential_file}"
  installation_root="$(cd "$(dirname "${env_file}")/../.." && pwd)"
  entrypoint="${installation_root}/lib/buzz-deploy/utility_entrypoint.sh"

  local run_status=0

  docker run --rm \
    --entrypoint /bin/sh \
    --platform "${platform}" \
    --user "${host_uid}:${host_gid}" \
    --read-only \
    --security-opt no-new-privileges:true \
    --cap-drop ALL \
    --tmpfs "/mc-config:rw,noexec,nosuid,nodev,size=8m,mode=0700,uid=${host_uid},gid=${host_gid}" \
    --network "${network_id}" \
    --label "com.docker.compose.project=${project_name}" \
    --label "com.buzz.utility.operation=${operation}" \
    -v "${host_dir}:/staging:${mount_mode}" \
    -v "${credential_file}:/run/buzz-credentials/minio:ro" \
    -v "${entrypoint}:/opt/buzz/utility-entrypoint.sh:ro" \
    "${image}" \
    /opt/buzz/utility-entrypoint.sh "${operation}" || run_status=$?

  local cleanup_status=0
  rm -f -- "${credential_file}" || cleanup_status=1
  rmdir -- "${credential_dir}" || cleanup_status=1
  if [[ ${cleanup_status} -ne 0 ]]; then
    echo "FAIL: Test MinIO credential cleanup failed." >&2
  fi
  if [[ ${run_status} -ne 0 ]]; then
    return "${run_status}"
  fi
  return "${cleanup_status}"
}

run_test_filesystem_container() {
  local platform="$1"
  local project_name="$2"
  local volume_id="$3"
  local mount_mode="$4"
  local image="$5"
  shift 5

  assert_disposable_project_name "${project_name}" || return 1
  if [[ "${mount_mode}" != "ro" && "${mount_mode}" != "rw" ]]; then
    echo "FAIL: Invalid test filesystem mount mode '${mount_mode}'." >&2
    return 1
  fi

  docker run --rm \
    --platform "${platform}" \
    --read-only \
    --security-opt no-new-privileges:true \
    --cap-drop ALL \
    --network none \
    --label "com.docker.compose.project=${project_name}" \
    --label "com.buzz.test.disposable=true" \
    -v "${volume_id}:/target/volume:${mount_mode}" \
    "${image}" "$@"
}

cleanup_disposable_docker_project() {
  local project_name="$1"
  local project_workdir="$2"
  local platform="$3"
  local cleanup_status=0

  assert_disposable_project_name "${project_name}" || return 1

  if ! command -v docker >/dev/null 2>&1; then
    echo "FAIL: Docker disappeared before cleanup of '${project_name}'." >&2
    return 1
  fi

  echo "[CLEANUP] Tearing down exact disposable project ${project_name}..."
  if [[ -f "${project_workdir}/deploy/compose/.env" ]]; then
    local mode
    if ! mode="$(sed -n 's/^EXPOSURE_MODE=//p' "${project_workdir}/deploy/compose/.env")"; then
      echo "FAIL: Could not read cleanup exposure mode for '${project_name}'." >&2
      cleanup_status=1
      mode=""
    fi

    local compose_flags=(
      "-p" "${project_name}"
      "--env-file" "${project_workdir}/deploy/compose/.env"
      "-f" "${project_workdir}/deploy/compose/compose.yml"
      "-f" "${project_workdir}/deploy/overrides/compose.images.yml"
    )
    if [[ "${mode}" == "public-tls" ]]; then
      compose_flags+=(
        "-f" "${project_workdir}/deploy/compose/compose.caddy.yml"
        "-f" "${project_workdir}/deploy/overrides/compose.caddy.images.yml"
      )
    elif [[ "${mode}" == "local" ]]; then
      compose_flags+=("-f" "${project_workdir}/deploy/overrides/compose.local.yml")
    else
      echo "FAIL: Invalid or missing cleanup exposure mode '${mode}' for '${project_name}'." >&2
      cleanup_status=1
    fi

    if [[ "${mode}" == "local" || "${mode}" == "public-tls" ]]; then
      if ! DOCKER_DEFAULT_PLATFORM="${platform}" BUZZ_DOCKER_PLATFORM="${platform}" \
        docker compose "${compose_flags[@]}" down -v --remove-orphans; then
        echo "FAIL: Exact Compose cleanup failed for '${project_name}'." >&2
        cleanup_status=1
      fi
    fi
  fi

  # Remove only resources carrying this exact Compose project label. This also
  # covers resources from a previous exposure mode after reconfiguration.
  remove_exact_project_resources "${project_name}" containers || cleanup_status=1
  remove_exact_project_resources "${project_name}" volumes || cleanup_status=1
  remove_exact_project_resources "${project_name}" networks || cleanup_status=1
  assert_no_exact_project_resources "${project_name}" || cleanup_status=1

  return "${cleanup_status}"
}
