#!/usr/bin/env bash
set -euo pipefail

# Common Test Helpers for buzz_deploy static tests

TEST_TMPDIR=""

setup_test_env() {
  TEST_TMPDIR="$(mktemp -d)"
  export TEST_TMPDIR
}

teardown_test_env() {
  if [[ -n "${TEST_TMPDIR:-}" && -d "${TEST_TMPDIR}" ]]; then
    rm -rf "${TEST_TMPDIR}"
  fi
}

assert_equals() {
  local expected="$1"
  local actual="$2"
  local msg="${3:-Values do not match}"
  if [[ "${expected}" != "${actual}" ]]; then
    echo "FAIL: ${msg}" >&2
    echo "  Expected: '${expected}'" >&2
    echo "  Actual:   '${actual}'" >&2
    exit 1
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="${3:-Pattern not found in output}"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    echo "FAIL: ${msg}" >&2
    echo "  Pattern '${needle}' not found in:" >&2
    echo "${haystack}" >&2
    exit 1
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="${3:-Pattern unexpectedly found in output}"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    echo "FAIL: ${msg}" >&2
    echo "  Pattern '${needle}' unexpectedly found in:" >&2
    echo "${haystack}" >&2
    exit 1
  fi
}

assert_status() {
  local expected_status="$1"
  shift
  set +e
  "$@" >/dev/null 2>&1
  local status="$?"
  set -e
  if [[ "${status}" -ne "${expected_status}" ]]; then
    echo "FAIL: Command '$*' exited with status ${status}, expected ${expected_status}" >&2
    exit 1
  fi
}
