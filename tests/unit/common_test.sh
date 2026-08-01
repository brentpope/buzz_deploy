#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"

echo "=== Running common safety primitive unit tests ==="

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf -- "${TMP_DIR}"
}
trap cleanup EXIT

mkdir -p "${TMP_DIR}/bin" "${TMP_DIR}/state"
cat > "${TMP_DIR}/bin/flock" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-n" ]]; then
  exit 0
fi
if [[ "${1:-}" == "-u" ]]; then
  echo "fixture flock unlock failure" >&2
  exit 73
fi
exit 2
EOF
chmod +x "${TMP_DIR}/bin/flock"

PATH="${TMP_DIR}/bin:${PATH}"
STATE_DIR="${TMP_DIR}/state"
LOCK_FILE="${STATE_DIR}/operation.lock"

set +e
release_output="$({ acquire_op_lock; release_op_lock; } 2>&1)"
release_status=$?
set -e
if [[ ${release_status} -ne 4 || "${release_output}" != *"Operation lock cleanup failed"* ]]; then
  echo "FAIL: Explicit operation-lock release suppressed its cleanup failure." >&2
  echo "status=${release_status} output=${release_output}" >&2
  exit 1
fi

set +e
die_output="$({ acquire_op_lock; die 9 "forced primary failure"; } 2>&1)"
die_status=$?
set -e
if [[ ${die_status} -ne 9 || "${die_output}" != *"Operation lock cleanup failed"* ]]; then
  echo "FAIL: Failure-path operation-lock cleanup was not reported without replacing the primary status." >&2
  echo "status=${die_status} output=${die_output}" >&2
  exit 1
fi

echo "PASS: Common safety primitive unit tests passed."
