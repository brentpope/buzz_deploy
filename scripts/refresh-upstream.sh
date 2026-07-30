#!/usr/bin/env bash
# scripts/refresh-upstream.sh - Maintainer-only tool to refresh vendored bundle from upstream commit

set -euo pipefail

REF=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref)
      [[ $# -lt 2 ]] && { echo "Error: --ref requires a commit SHA" >&2; exit 2; }
      REF="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${REF}" ]]; then
  echo "Usage: ./scripts/refresh-upstream.sh --ref <40-character-commit-sha>" >&2
  exit 2
fi

if ! [[ "${REF}" =~ ^[0-9a-fA-F]{40}$ ]]; then
  echo "Error: --ref must be a 40-character hexadecimal commit SHA" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM_BASE="https://raw.githubusercontent.com/block/buzz/${REF}/deploy/compose"

echo "Refreshing vendored upstream files from commit ${REF}..."

TMP_DIR="$(mktemp -d)"
cleanup_refresh() {
  rm -rf "${TMP_DIR}" 2>/dev/null || true
}
trap cleanup_refresh EXIT

# Download files atomically with --fail
curl --fail -sSL "${UPSTREAM_BASE}/compose.yml" -o "${TMP_DIR}/compose.yml"
curl --fail -sSL "${UPSTREAM_BASE}/compose.caddy.yml" -o "${TMP_DIR}/compose.caddy.yml"
curl --fail -sSL "${UPSTREAM_BASE}/.env.example" -o "${TMP_DIR}/.env.example"
curl --fail -sSL "${UPSTREAM_BASE}/Caddyfile" -o "${TMP_DIR}/Caddyfile"
curl --fail -sSL "${UPSTREAM_BASE}/README.md" -o "${TMP_DIR}/README.upstream.md"
curl --fail -sSL "${UPSTREAM_BASE}/run.sh" -o "${TMP_DIR}/run.upstream.sh"
chmod -x "${TMP_DIR}/run.upstream.sh"

# Move files into place
cp "${TMP_DIR}/compose.yml" "${SCRIPT_DIR}/deploy/compose/compose.yml"
cp "${TMP_DIR}/compose.caddy.yml" "${SCRIPT_DIR}/deploy/compose/compose.caddy.yml"
cp "${TMP_DIR}/.env.example" "${SCRIPT_DIR}/deploy/compose/.env.example"
cp "${TMP_DIR}/Caddyfile" "${SCRIPT_DIR}/deploy/compose/Caddyfile"
cp "${TMP_DIR}/README.upstream.md" "${SCRIPT_DIR}/deploy/compose/README.upstream.md"
cp "${TMP_DIR}/run.upstream.sh" "${SCRIPT_DIR}/deploy/compose/run.upstream.sh"

echo "Computing SHA-256 hashes and updating provenance lock..."
python3 -c '
import json, hashlib, os, datetime

repo_dir = "'"${SCRIPT_DIR}"'"
lock_path = os.path.join(repo_dir, "deploy/upstream.lock.json")

with open(lock_path) as f:
    lock = json.load(f)

lock["upstream"]["commit"] = "'"${REF}"'"
lock["upstream"]["reviewed_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

for item in lock["files"]:
    dest = item["destination"]
    filepath = os.path.join(repo_dir, dest)
    with open(filepath, "rb") as gf:
        item["sha256"] = hashlib.sha256(gf.read()).hexdigest()

with open(lock_path, "w") as f:
    json.dump(lock, f, indent=2)
    f.write("\n")

print("Updated deploy/upstream.lock.json")
'

echo "Refresh complete. Review changes with 'git diff'."
