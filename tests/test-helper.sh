#!/usr/bin/env bash
set -euo pipefail

# Common Test Helpers for buzz_deploy static tests

TEST_TMPDIR=""

setup_test_env() {
  TEST_TMPDIR="$(mktemp -d)"
  export TEST_TMPDIR
  local repo_src="${SCRIPT_DIR}"
  local repo_dst="${TEST_TMPDIR}/repo"
  mkdir -p "${repo_dst}"
  cp -r "${repo_src}/lib" "${repo_src}/deploy" "${repo_src}/buzz-deploy" "${repo_dst}/"
  export REPO_ROOT="${repo_dst}"
  export STATE_DIR="${repo_dst}/.buzz-deploy"
  export LOCK_FILE="${STATE_DIR}/operation.lock"
  export BUZZ_TEST_MODE=1
}

setup_mock_docker() {
  local bin_dir="${TEST_TMPDIR}/bin"
  mkdir -p "${bin_dir}"
  cat <<'MOCK' > "${bin_dir}/docker"
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "info" ]]; then
  exit 0
fi

if [[ "${1:-}" == "version" ]]; then
  echo "24.0.5"
  exit 0
fi

if [[ "${1:-}" == "compose" ]]; then
  shift
  if [[ "${1:-}" == "version" ]]; then
    echo "2.24.4"
    exit 0
  fi
  args="$*"
  if [[ "${args}" == *"ps --services"* ]]; then
    echo "postgres"
    echo "redis"
    echo "minio"
    echo "relay"
    exit 0
  fi
  if [[ "${args}" == *"exec -T postgres pg_dump"* ]]; then
    printf "PGDMP_DUMMY_HEADER_CONTENT_DATA\n"
    exit 0
  fi
  if [[ "${args}" == *"exec -T postgres pg_isready"* ]]; then
    exit 0
  fi
  if [[ "${args}" == *"exec -T postgres pg_restore"* ]]; then
    cat >/dev/null || true
    exit 0
  fi
  if [[ "${args}" == *"exec -T redis sh -c"* || "${args}" == *"exec -T redis redis-cli"* ]]; then
    exit 0
  fi
  if [[ "${args}" == *"exec -T redis cat /data/dump.rdb"* ]]; then
    printf "REDIS_DUMMY_HEADER_CONTENT_DATA\n"
    exit 0
  fi

  if [[ "${args}" == *"run --rm"* || "${args}" == *"exec -T minio tar"* || "${args}" == *"exec -T relay tar"* || "${args}" == *"exec -T caddy tar"* ]]; then
    if [[ "${args}" == *"tar -czf"* ]]; then
      d="$(mktemp -d)"
      echo "dummy" > "${d}/data.txt"
      tar -czf - -C "${d}" .
      rm -rf "${d}"
    fi
    exit 0
  fi

  if [[ "${args}" == *"pull"* || "${args}" == *"stop"* || "${args}" == *"start"* || "${args}" == *"down"* || "${args}" == *"up"* || "${args}" == *"cp"* || "${args}" == *"config"* ]]; then
    exit 0
  fi
  exit 0
fi

exit 0
MOCK
  chmod +x "${bin_dir}/docker"
  export PATH="${bin_dir}:${PATH}"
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
