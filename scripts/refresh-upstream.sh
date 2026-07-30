#!/usr/bin/env bash
# scripts/refresh-upstream.sh - Maintainer-only tool to refresh vendored bundle from upstream commit

set -euo pipefail

REF=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref)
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

mkdir -p "${SCRIPT_DIR}/deploy/compose"

curl -sSL "${UPSTREAM_BASE}/compose.yml" -o "${SCRIPT_DIR}/deploy/compose/compose.yml"
curl -sSL "${UPSTREAM_BASE}/compose.caddy.yml" -o "${SCRIPT_DIR}/deploy/compose/compose.caddy.yml"
curl -sSL "${UPSTREAM_BASE}/.env.example" -o "${SCRIPT_DIR}/deploy/compose/.env.example"
curl -sSL "${UPSTREAM_BASE}/Caddyfile" -o "${SCRIPT_DIR}/deploy/compose/Caddyfile"
curl -sSL "${UPSTREAM_BASE}/README.md" -o "${SCRIPT_DIR}/deploy/compose/README.upstream.md"
curl -sSL "${UPSTREAM_BASE}/run.sh" -o "${SCRIPT_DIR}/deploy/compose/run.upstream.sh"
chmod -x "${SCRIPT_DIR}/deploy/compose/run.upstream.sh"

echo "Computing SHA-256 hashes..."
python3 -c '
import json, hashlib, os

repo_dir = "'"${SCRIPT_DIR}"'"
lock_path = os.path.join(repo_dir, "deploy/upstream.lock.json")

with open(lock_path) as f:
    lock = json.load(f)

lock["upstream"]["commit"] = "'"${REF}"'"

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
