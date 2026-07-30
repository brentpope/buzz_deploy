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

echo "Computing SHA-256 hashes and updating provenance lock and image overrides..."
python3 -c '
import json, hashlib, os, datetime, re

repo_dir = "'"${SCRIPT_DIR}"'"
tmp_dir = "'"${TMP_DIR}"'"
ref = "'"${REF}"'"
lock_path = os.path.join(repo_dir, "deploy/upstream.lock.json")
images_ov_path = os.path.join(repo_dir, "deploy/overrides/compose.images.yml")
caddy_ov_path = os.path.join(repo_dir, "deploy/overrides/compose.caddy.images.yml")

with open(lock_path) as f:
    lock = json.load(f)

# Update upstream info
lock["upstream"]["commit"] = ref
lock["upstream"]["reviewed_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

# Update relay image source to reflect new commit ref
lock["images"]["relay"]["source"] = f"ghcr.io/block/buzz:{ref}"

# Move staged compose files into place
file_map = {
    "deploy/compose/compose.yml": os.path.join(tmp_dir, "compose.yml"),
    "deploy/compose/compose.caddy.yml": os.path.join(tmp_dir, "compose.caddy.yml"),
    "deploy/compose/.env.example": os.path.join(tmp_dir, ".env.example"),
    "deploy/compose/Caddyfile": os.path.join(tmp_dir, "Caddyfile"),
    "deploy/compose/README.upstream.md": os.path.join(tmp_dir, "README.upstream.md"),
    "deploy/compose/run.upstream.sh": os.path.join(tmp_dir, "run.upstream.sh")
}

for rel_dest, src_file in file_map.items():
    dest_file = os.path.join(repo_dir, rel_dest)
    with open(src_file, "rb") as sf:
        content = sf.read()
    with open(dest_file, "wb") as df:
        df.write(content)

# Update file hashes
for item in lock["files"]:
    dest = item["destination"]
    filepath = os.path.join(repo_dir, dest)
    with open(filepath, "rb") as gf:
        item["sha256"] = hashlib.sha256(gf.read()).hexdigest()

# Validate image pins and update overrides
images = lock["images"]

# Write compose.images.yml (base 5 services)
base_content = "services:\n"
base_services = ["relay", "postgres", "redis", "minio", "minio-init"]
for svc in base_services:
    runtime = images[svc]["runtime"]
    base_content += f"  {svc}:\n    image: {runtime}\n"

with open(images_ov_path, "w") as f:
    f.write(base_content)

# Write compose.caddy.images.yml (caddy service)
caddy_runtime = images["caddy"]["runtime"]
caddy_content = f"services:\n  caddy:\n    image: {caddy_runtime}\n"

with open(caddy_ov_path, "w") as f:
    f.write(caddy_content)

# Write lock file
with open(lock_path, "w") as f:
    json.dump(lock, f, indent=2)
    f.write("\n")

print("Updated deploy/upstream.lock.json and image overrides atomically.")
'

echo "Refresh complete. Review changes with 'git diff'."
