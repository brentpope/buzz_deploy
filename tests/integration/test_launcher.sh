#!/usr/bin/env bash
# Creates a disposable, copied installation with a source-local project ID.

set -euo pipefail

TEST_LAUNCHER_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

create_test_installation() {
  local project_name="$1"
  local destination="$2"

  if [[ ! "${project_name}" =~ ^buzz-disp-[a-z0-9_-]+$ ]]; then
    echo "FAIL: Test launcher requires a disposable project identity, got '${project_name}'." >&2
    return 1
  fi
  if [[ "${project_name}" == "buzz-prod" ]]; then
    echo "FAIL: Test launcher will never create the production project." >&2
    return 1
  fi
  if [[ "${destination}" != /* || -L "${destination}" ]]; then
    echo "FAIL: Test launcher destination must be an absolute non-symlink path." >&2
    return 1
  fi
  if [[ -e "${destination}" && ! -d "${destination}" ]]; then
    echo "FAIL: Test launcher destination is not a directory: ${destination}" >&2
    return 1
  fi
  if [[ -d "${destination}" && -n "$(find "${destination}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    echo "FAIL: Test launcher destination is not empty: ${destination}" >&2
    return 1
  fi
  if [[ -e "${TEST_LAUNCHER_REPO_ROOT}/deploy/compose/.env" ]]; then
    echo "FAIL: Test launcher refuses to copy a configured installation or its secrets." >&2
    return 1
  fi

  mkdir -p "${destination}"
  chmod 0700 "${destination}"
  cp -R \
    "${TEST_LAUNCHER_REPO_ROOT}/lib" \
    "${TEST_LAUNCHER_REPO_ROOT}/deploy" \
    "${TEST_LAUNCHER_REPO_ROOT}/buzz-deploy" \
    "${destination}/"
  chmod +x "${destination}/buzz-deploy" "${destination}/lib/buzz-deploy/"*.sh

  local compose_module="${destination}/lib/buzz-deploy/compose.sh"
  local fixed_project_count
  fixed_project_count="$(grep -c '^PROJECT_NAME="buzz-prod"$' "${compose_module}")"
  if [[ "${fixed_project_count}" -ne 1 ]]; then
    echo "FAIL: Test launcher could not identify the fixed production project assignment." >&2
    return 1
  fi
  sed -i "s/^PROJECT_NAME=\"buzz-prod\"$/PROJECT_NAME=\"${project_name}\"/" "${compose_module}"

  mkdir -p "${destination}/.buzz-deploy"
  chmod 0700 "${destination}/.buzz-deploy"
  printf '{"schema":"buzz-deploy-test-installation/v1","project_name":"%s"}\n' \
    "${project_name}" > "${destination}/.buzz-deploy/test-installation.json"
  chmod 0600 "${destination}/.buzz-deploy/test-installation.json"
}
