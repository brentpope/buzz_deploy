#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/tests/test-helper.sh"

echo "=== Running archive protocol unit tests ==="

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_DIR}" 2>/dev/null || true
}
trap cleanup EXIT

LOCK_FILE="${SCRIPT_DIR}/deploy/upstream.lock.json"
LOCK_SHA="$(sha256sum "${LOCK_FILE}" | awk '{print $1}')"
COMMIT="$(python3 -c 'import json; print(json.load(open("'"${LOCK_FILE}"'"))["upstream"]["commit"])')"

# 1. Create a valid staging directory
STAGE_DIR="${TMP_DIR}/valid_stage"
mkdir -p "${STAGE_DIR}/metadata" "${STAGE_DIR}/payload"

cp "${LOCK_FILE}" "${STAGE_DIR}/metadata/source-lock.json"
echo '{"bucket": "buzz-media"}' > "${STAGE_DIR}/metadata/minio-inventory.json"
echo '{"volume_format_version": 1}' > "${STAGE_DIR}/metadata/git-inventory.json"
echo 'EXPOSURE_MODE=local' > "${STAGE_DIR}/payload/config.env"
printf "PGDMP56789" > "${STAGE_DIR}/payload/postgresql.dump"
printf "REDIS12345" > "${STAGE_DIR}/payload/redis.rdb"
EMPTY_TAR_SRC="${TMP_DIR}/empty_tar_src"
mkdir -p "${EMPTY_TAR_SRC}"
tar -cf "${STAGE_DIR}/payload/minio.objects.tar" -C "${EMPTY_TAR_SRC}" .
tar -cf "${STAGE_DIR}/payload/git.volume.tar" -C "${EMPTY_TAR_SRC}" .

# Create valid manifest
python3 - "${STAGE_DIR}" "${COMMIT}" "${LOCK_SHA}" << 'EOF'
import os, json, hashlib, sys

stage_dir = sys.argv[1]
commit = sys.argv[2]
lock_sha = sys.argv[3]

rel_components = [
    "metadata/source-lock.json",
    "metadata/minio-inventory.json",
    "metadata/git-inventory.json",
    "payload/config.env",
    "payload/postgresql.dump",
    "payload/redis.rdb",
    "payload/minio.objects.tar",
    "payload/git.volume.tar"
]

components_map = {}
for rel in rel_components:
    full_p = os.path.join(stage_dir, rel)
    sz = os.path.getsize(full_p)
    with open(full_p, "rb") as fp:
        h = hashlib.sha256(fp.read()).hexdigest()
    components_map[rel] = {
        "media_type": "application/octet-stream",
        "size_bytes": sz,
        "sha256": h
    }

manifest = {
    "protocol": "buzz-deploy-backup/v2",
    "protocol_version": "2.0.0",
    "created_at": "2026-07-31T00:00:00Z",
    "wrapper_version": "1.0.0",
    "project_name": "test-proj",
    "exposure_mode": "local",
    "upstream_commit": commit,
    "source_lock_sha256": lock_sha,
    "images": {},
    "utilities": {},
    "stores": {},
    "components": components_map
}

with open(os.path.join(stage_dir, "manifest.json"), "w") as fp:
    json.dump(manifest, fp, indent=2)
EOF

VALID_TAR="${TMP_DIR}/valid.tar.gz"
python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" create --staging-dir "${STAGE_DIR}" --output-archive "${VALID_TAR}"

# Validate valid archive
EXTRACT_DIR="${TMP_DIR}/extract_valid"
python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" validate \
  --archive "${VALID_TAR}" \
  --staging-dir "${EXTRACT_DIR}" \
  --expected-project "test-proj" \
  --expected-mode "local" \
  --lock-file "${LOCK_FILE}" >/dev/null

echo "OK: Valid archive validation passed."

# 2. Test traversal attack rejection
TRAVERSAL_TAR="${TMP_DIR}/traversal.tar.gz"
python3 - "${STAGE_DIR}" "${TRAVERSAL_TAR}" << 'EOF'
import tarfile, sys, os
stage_dir = sys.argv[1]
out_tar = sys.argv[2]
with tarfile.open(out_tar, "w:gz") as t:
    t.add(os.path.join(stage_dir, "manifest.json"), arcname="manifest.json")
    t.add(os.path.join(stage_dir, "payload/config.env"), arcname="../etc/passwd")
EOF

set +e
python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" validate \
  --archive "${TRAVERSAL_TAR}" \
  --staging-dir "${TMP_DIR}/extract_trav" \
  --expected-project "test-proj" \
  --expected-mode "local" \
  --lock-file "${LOCK_FILE}" 2>/dev/null
TRAV_RES=$?
set -e
if [[ ${TRAV_RES} -eq 0 ]]; then
  echo "FAIL: Traversal attack archive should have been rejected" >&2
  exit 1
fi
echo "OK: Path traversal attack rejected."

# 3. Test checksum mismatch rejection
BAD_HASH_TAR="${TMP_DIR}/bad_hash.tar.gz"
python3 - "${STAGE_DIR}" "${BAD_HASH_TAR}" << 'EOF'
import json, tarfile, sys, os
stage_dir = sys.argv[1]
out_tar = sys.argv[2]
with open(os.path.join(stage_dir, "manifest.json")) as f:
    mf = json.load(f)
mf["components"]["payload/config.env"]["sha256"] = "0000000000000000000000000000000000000000000000000000000000000000"
with open(os.path.join(stage_dir, "manifest.json"), "w") as f:
    json.dump(mf, f)

with tarfile.open(out_tar, "w:gz") as t:
    for root, dirs, files in os.walk(stage_dir):
        for file in files:
            full = os.path.join(root, file)
            rel = os.path.relpath(full, stage_dir)
            t.add(full, arcname=rel)
EOF

set +e
python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" validate \
  --archive "${BAD_HASH_TAR}" \
  --staging-dir "${TMP_DIR}/extract_bad_hash" \
  --expected-project "test-proj" \
  --expected-mode "local" \
  --lock-file "${LOCK_FILE}" 2>/dev/null
HASH_RES=$?
set -e
if [[ ${HASH_RES} -eq 0 ]]; then
  echo "FAIL: Checksum mismatch archive should have been rejected" >&2
  exit 1
fi
echo "OK: Checksum mismatch rejected."

echo "PASS: Archive protocol unit tests passed."
