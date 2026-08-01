#!/usr/bin/env bash
set -euo pipefail

# Common Test Helpers for buzz_deploy static & integration tests

if [[ -n "${SCRIPT_DIR:-}" && -f "${SCRIPT_DIR}/lib/buzz-deploy/common.sh" ]]; then
  # shellcheck source=lib/buzz-deploy/common.sh
  source "${SCRIPT_DIR}/lib/buzz-deploy/common.sh"
fi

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
}

hide_docker() {
  local no_docker_dir="${TEST_TMPDIR}/no_docker_bin"
  mkdir -p "${no_docker_dir}"
  for bin in /usr/bin/* /bin/*; do
    if [[ -f "${bin}" && "$(basename "${bin}")" != "docker" ]]; then
      ln -s "${bin}" "${no_docker_dir}/$(basename "${bin}")" 2>/dev/null || true
    fi
  done
  export PATH="${no_docker_dir}"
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

if [[ "${1:-}" == "volume" ]]; then
  shift
  cmd="${1:-}"
  shift
  if [[ "${cmd}" == "inspect" ]]; then
    vol="$1"
    lbl="postgres"
    if [[ "${vol}" == *"redis"* ]]; then lbl="redis"; fi
    if [[ "${vol}" == *"minio"* ]]; then lbl="minio"; fi
    if [[ "${vol}" == *"git"* ]]; then lbl="git"; fi
    if [[ "${vol}" == *"caddy-data"* ]]; then lbl="caddy-data"; fi
    if [[ "${vol}" == *"caddy-config"* ]]; then lbl="caddy-config"; fi
    echo "[{\"Name\": \"${vol}\", \"Labels\": {\"com.buzz.volume\": \"${lbl}\"}}]"
    exit 0
  fi
  if [[ "${cmd}" == "rm" ]]; then
    printf 'docker volume rm %s\n' "$*" >> "$(dirname "$0")/mutations"
    exit 0
  fi
  if [[ "${cmd}" == "ls" ]]; then
    if [[ -f "$(dirname "$0")/fail-resource-query" ]]; then
      exit 42
    fi
    exit 0
  fi
  exit 0
fi

if [[ "${1:-}" == "run" ]]; then
  args="$*"
  printf 'docker run %s\n' "${args}" >> "$(dirname "$0")/mutations"
  # Extract host_dir mount from args
  host_dir=""
  for arg in "$@"; do
    if [[ "${arg}" == *":/target_host:rw" || "${arg}" == *":/target_host:ro" || "${arg}" == *":/staging:rw" ]]; then
      host_dir="${arg%%:*}"
    fi
  done

  if [[ "${args}" == *"backup-redis"* ]]; then
    if [[ -n "${host_dir}" ]]; then
      mkdir -p "${host_dir}"
      printf "REDIS" > "${host_dir}/redis.rdb"
    fi
    exit 0
  fi
  if [[ "${args}" == *"backup-minio-tar"* ]]; then
    if [[ -n "${host_dir}" ]]; then
      mkdir -p "${host_dir}/payload"
      EMPTY_DIR="$(mktemp -d)"
      tar -cf "${host_dir}/payload/minio.objects.tar" -C "${EMPTY_DIR}" .
      rm -rf "${EMPTY_DIR}"
    fi
    exit 0
  fi
  if [[ "${args}" == *"backup-git"* ]]; then
    if [[ -n "${host_dir}" ]]; then
      mkdir -p "${host_dir}"
      EMPTY_DIR="$(mktemp -d)"
      tar -cf "${host_dir}/git.volume.tar" -C "${EMPTY_DIR}" .
      rm -rf "${EMPTY_DIR}"
    fi
    exit 0
  fi
  if [[ "${args}" == *"backup-caddy-data"* ]]; then
    if [[ -n "${host_dir}" ]]; then
      mkdir -p "${host_dir}"
      EMPTY_DIR="$(mktemp -d)"
      tar -cf "${host_dir}/caddy-data.volume.tar" -C "${EMPTY_DIR}" .
      rm -rf "${EMPTY_DIR}"
    fi
    exit 0
  fi
  if [[ "${args}" == *"backup-caddy-config"* ]]; then
    if [[ -n "${host_dir}" ]]; then
      mkdir -p "${host_dir}"
      EMPTY_DIR="$(mktemp -d)"
      tar -cf "${host_dir}/caddy-config.volume.tar" -C "${EMPTY_DIR}" .
      rm -rf "${EMPTY_DIR}"
    fi
    exit 0
  fi
  if [[ "${args}" == *"minio-backup"* || "${args}" == *"minio-restore"* ]]; then
    exit 0
  fi
  exit 0
fi

if [[ "${1:-}" == "ps" ]]; then
  if [[ -f "$(dirname "$0")/fail-resource-query" ]]; then
    exit 42
  fi
  exit 0
fi

if [[ "${1:-}" == "compose" ]]; then
  shift
  if [[ "${1:-}" == "version" ]]; then
    echo "2.24.4"
    exit 0
  fi
  args="$*"
  if [[ "${args}" == *"config --quiet"* && -f "$(dirname "$0")/fail-config-quiet" ]]; then
    exit 42
  fi
  if [[ "${args}" == *"up -d --wait"* && -f "$(dirname "$0")/fail-up-wait-once" ]]; then
    rm -f "$(dirname "$0")/fail-up-wait-once"
    printf 'docker compose %s [forced-failure]\n' "${args}" >> "$(dirname "$0")/mutations"
    exit 42
  fi
  if [[ "${args}" == *"config --format json"* ]]; then
    cat <<'JSON'
{
  "services": {
    "relay": {}, "postgres": {}, "redis": {}, "minio": {}, "minio-init": {}
  },
  "volumes": {
    "buzz-postgres-data": {"name": "buzz-prod_buzz-postgres-data", "labels": {"com.buzz.volume": "postgres"}},
    "buzz-redis-data": {"name": "buzz-prod_buzz-redis-data", "labels": {"com.buzz.volume": "redis"}},
    "buzz-minio-data": {"name": "buzz-prod_buzz-minio-data", "labels": {"com.buzz.volume": "minio"}},
    "buzz-git-data": {"name": "buzz-prod_buzz-git-data", "labels": {"com.buzz.volume": "git"}},
    "buzz-caddy-data": {"name": "buzz-prod_buzz-caddy-data", "labels": {"com.buzz.volume": "caddy-data"}},
    "buzz-caddy-config": {"name": "buzz-prod_buzz-caddy-config", "labels": {"com.buzz.volume": "caddy-config"}}
  },
  "networks": {
    "buzz-net": {"name": "buzz-prod_buzz-net"}
  }
}
JSON
    exit 0
  fi

  if [[ "${args}" == *"ps --services"* ]]; then
    echo "postgres"
    echo "redis"
    echo "minio"
    echo "relay"
    echo "caddy"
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
    if [[ "${args}" == *"ping"* ]]; then
      echo "PONG"
    fi
    exit 0
  fi

  if [[ "${args}" == *"stop"* || "${args}" == *"start"* || "${args}" == *"down"* || "${args}" == *"up"* ]]; then
    printf 'docker compose %s\n' "${args}" >> "$(dirname "$0")/mutations"
    exit 0
  fi
  if [[ "${args}" == *"pull"* || "${args}" == *"cp"* || "${args}" == *"config"* ]]; then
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
