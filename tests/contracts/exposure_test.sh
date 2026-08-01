#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running exposure contract tests ==="

LOCAL_OVERRIDE="${SCRIPT_DIR}/deploy/overrides/compose.local.yml"
if [[ ! -f "${LOCAL_OVERRIDE}" ]]; then
  echo "FAIL: Missing local override file ${LOCAL_OVERRIDE}" >&2
  exit 1
fi

# 1. Local override must explicitly bind 127.0.0.1
if ! grep -q "127.0.0.1" "${LOCAL_OVERRIDE}"; then
  echo "FAIL: deploy/overrides/compose.local.yml must bind to 127.0.0.1" >&2
  exit 1
fi

# 2. Local override must replace the upstream ports list. Compose's !reset tag
# clears the list entirely; !override both removes 0.0.0.0 and installs the
# required loopback mapping.
if ! grep -q "ports: !override" "${LOCAL_OVERRIDE}"; then
  echo "FAIL: deploy/overrides/compose.local.yml must replace the ports list" >&2
  exit 1
fi

# 3. Base compose file must not expose database, redis, or minio to host
BASE_COMPOSE="${SCRIPT_DIR}/deploy/compose/compose.yml"
for service in postgres redis minio minio-init; do
  # Ensure no ports mapping under service in compose.yml
  python3 -c '
import yaml, sys
with open("'"${BASE_COMPOSE}"'") as f:
    data = yaml.safe_load(f)
svc = data.get("services", {}).get("'"${service}"'", {})
if "ports" in svc:
    print(f"FAIL: Service {service} must not publish host ports in base compose.yml")
    sys.exit(1)
'
done

echo "PASS: Exposure contracts verified."
