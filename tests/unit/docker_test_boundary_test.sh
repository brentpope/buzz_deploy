#!/usr/bin/env bash
# Verify disposable helper-container and CI architecture boundaries.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

for script in \
  "${REPO_ROOT}/tests/integration/backup_restore_test.sh" \
  "${REPO_ROOT}/tests/integration/upgrade_test.sh"; do
  if grep -Eq '^[[:space:]]*docker[[:space:]]+run([[:space:]]|$)' "${script}"; then
    echo "FAIL: ${script#"${REPO_ROOT}/"} launches an unlabeled raw Docker helper container." >&2
    exit 1
  fi
done

if ! grep -q -- '--label "com.docker.compose.project=${project_name}"' \
  "${REPO_ROOT}/tests/integration/docker_test_helpers.sh"; then
  echo "FAIL: Shared Docker test helpers do not apply the exact disposable project label." >&2
  exit 1
fi

python3 - "${REPO_ROOT}/.github/workflows/ci.yml" <<'PY'
import sys

workflow = open(sys.argv[1], encoding="utf-8").read()
local_job = workflow.split("  integration-local:", 1)[1].split(
    "  integration-arm64-emulation:", 1
)[0]
if "./tests/run-integration.sh" in local_job and "docker/setup-qemu-action@" not in local_job:
    raise SystemExit(
        "FAIL: Aggregate integration CI invokes the arm64 gate without installing QEMU."
    )
PY

echo "PASS: Docker helper containers and aggregate CI use explicit isolation prerequisites."
