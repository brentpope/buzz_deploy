#!/usr/bin/env bash
# tests/run-static.sh - Host-safe static test runner (No Docker required)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "=========================================="
echo " Running buzz_deploy Static Test Suite "
echo "=========================================="

ERRORS=0

# 1. Bash syntax check (bash -n)
echo "--> Checking Bash syntax (bash -n)..."
while IFS= read -r script; do
  if ! bash -n "${script}"; then
    echo "FAIL: Syntax error in ${script}" >&2
    ((ERRORS++))
  fi
done < <(find "${SCRIPT_DIR}" -type f \( -name "*.sh" -o -name "buzz-deploy" \))
echo "OK: Bash syntax check passed."

# 2. ShellCheck check if available
echo "--> Checking ShellCheck..."
if command -v shellcheck >/dev/null 2>&1; then
  while IFS= read -r script; do
    if ! shellcheck -e SC1090,SC1091 "${script}"; then
      echo "FAIL: ShellCheck reported errors in ${script}" >&2
      ((ERRORS++))
    fi
  done < <(find "${SCRIPT_DIR}" -type f \( -name "*.sh" -o -name "buzz-deploy" \) ! -path "*/deploy/compose/*")
  echo "OK: ShellCheck passed."
else
  echo "[NOTICE] ShellCheck is not installed locally. Install shellcheck for local linting."
fi

# 3. Run Contract Tests
echo "--> Running Contract Tests..."
for test_script in "${SCRIPT_DIR}"/tests/contracts/*_test.sh; do
  if [[ -f "${test_script}" ]]; then
    bash "${test_script}"
  fi
done

# 4. Run Unit Tests
echo "--> Running Unit Tests..."
for test_script in "${SCRIPT_DIR}"/tests/unit/*_test.sh; do
  if [[ -f "${test_script}" ]]; then
    bash "${test_script}"
  fi
done

python3 "${SCRIPT_DIR}/tests/unit/wizard_test.py"

# 5. Doctor static check
echo "--> Running Doctor Static Preflight..."
"${SCRIPT_DIR}/buzz-deploy" doctor --static

if [[ ${ERRORS} -gt 0 ]]; then
  echo "=========================================="
  echo " FAIL: ${ERRORS} static test errors encountered."
  echo "=========================================="
  exit 1
fi

echo "=========================================="
echo " PASS: All static tests passed successfully! "
echo "=========================================="
