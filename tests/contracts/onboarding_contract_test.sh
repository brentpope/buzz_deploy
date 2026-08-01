#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running onboarding documentation contract tests ==="

README=$(cat "${SCRIPT_DIR}/README.md")
CONFIG=$(cat "${SCRIPT_DIR}/docs/configuration.md")
TENANT_FARM=$(cat "${SCRIPT_DIR}/docs/tenant-farm-phase.md" 2>/dev/null || echo "")

# 1. README must state that no third-party API key is required
assert_contains "${README}" "No third-party API key is required" \
  "README must say no third-party API key is required"

# 2. Configuration guide must describe owner identity generation
assert_contains "${CONFIG}" "Generate a new Nostr owner identity" \
  "Configuration guide must describe generating a new Nostr owner identity"

# 3. Tenant-farm docs must state that customers never receive Docker or host access
assert_contains "${TENANT_FARM}" "customers never receive Docker or host access" \
  "Tenant farm phase doc must state customers never receive Docker or host access"

# 4. README must not instruct users to paste their private key
assert_not_contains "${README}" "paste your private key" \
  "README must not instruct users to paste their private key"

echo "PASS: Onboarding documentation contracts verified."