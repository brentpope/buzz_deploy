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
echo '{"bucket":"buzz-media","versioning":false,"retention":false,"encryption":false,"object_count":0,"total_bytes":0,"objects":[]}' > "${STAGE_DIR}/metadata/minio-inventory.json"
echo '{"volume_format_version":1,"entry_count":0,"entries":[]}' > "${STAGE_DIR}/metadata/git-inventory.json"
cat > "${STAGE_DIR}/payload/config.env" <<EOF
BUZZ_IMAGE=$(python3 -c 'import json; print(json.load(open("'"${LOCK_FILE}"'"))["images"]["relay"]["runtime"])')
EXPOSURE_MODE=local
BUZZ_HTTP_PORT=3000
CADDY_HTTP_PORT=80
CADDY_HTTPS_PORT=443
BUZZ_DOMAIN=127.0.0.1
RELAY_URL=ws://127.0.0.1:3000
BUZZ_MEDIA_BASE_URL=http://127.0.0.1:3000/media
BUZZ_MEDIA_SERVER_DOMAIN=127.0.0.1
BUZZ_CORS_ORIGINS=http://127.0.0.1:3000,http://localhost:3000
BUZZ_REQUIRE_AUTH_TOKEN=true
BUZZ_REQUIRE_RELAY_MEMBERSHIP=true
BUZZ_AUTO_MIGRATE=true
BUZZ_GIT_CONFORMANCE_PROBE=true
RELAY_OWNER_PUBKEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
BUZZ_RELAY_PRIVATE_KEY=1111111111111111111111111111111111111111111111111111111111111111
BUZZ_GIT_HOOK_HMAC_SECRET=2222222222222222222222222222222222222222222222222222222222222222
POSTGRES_USER=buzz
POSTGRES_DB=buzz
POSTGRES_PASSWORD=unit-postgres-secret
REDIS_PASSWORD=unit-redis-secret
BUZZ_S3_ACCESS_KEY=unit-minio-access
BUZZ_S3_SECRET_KEY=unit-minio-secret
BUZZ_S3_BUCKET=buzz-media
EOF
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
media_types = {
    "metadata/source-lock.json": "application/json",
    "metadata/minio-inventory.json": "application/json",
    "metadata/git-inventory.json": "application/json",
    "payload/config.env": "text/plain",
    "payload/postgresql.dump": "application/vnd.postgresql.custom",
    "payload/redis.rdb": "application/x-redis-rdb",
    "payload/minio.objects.tar": "application/x-tar",
    "payload/git.volume.tar": "application/x-tar"
}
for rel in rel_components:
    full_p = os.path.join(stage_dir, rel)
    sz = os.path.getsize(full_p)
    with open(full_p, "rb") as fp:
        h = hashlib.sha256(fp.read()).hexdigest()
    components_map[rel] = {
        "media_type": media_types[rel],
        "size_bytes": sz,
        "sha256": h
    }

with open(os.path.join(stage_dir, "metadata/source-lock.json")) as fp:
    lock = json.load(fp)

manifest = {
    "protocol": "buzz-deploy-backup/v2",
    "protocol_version": "2.0.0",
    "created_at": "2026-07-31T00:00:00Z",
    "wrapper_version": "1.0.0",
    "project_name": "test-proj",
    "exposure_mode": "local",
    "deployment_id": "sha256:" + lock_sha,
    "upstream_commit": commit,
    "source_lock_sha256": lock_sha,
    "images": {k: v["runtime"] for k, v in lock["images"].items()},
    "utilities": {k: v["runtime"] for k, v in lock["utilities"].items()},
    "stores": {
        "postgresql": {"db": "buzz", "user": "buzz", "major_version": 17, "dump_kind": "custom"},
        "redis": {"major_version": 7, "format": "rdb"},
        "minio": {"volume_format_version": 1, "bucket": "buzz-media"},
        "git": {"volume_format_version": 1}
    },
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

# Build structurally valid adversarial archives without changing the valid stage.
UNSUPPORTED_MODE_TAR="${TMP_DIR}/unsupported-mode.tar.gz"
MISSING_SIZE_TAR="${TMP_DIR}/missing-size.tar.gz"
EXTRA_UTILITY_TAR="${TMP_DIR}/extra-utility.tar.gz"
python3 - "${STAGE_DIR}" "${UNSUPPORTED_MODE_TAR}" "${MISSING_SIZE_TAR}" "${EXTRA_UTILITY_TAR}" <<'EOF'
import copy, io, json, os, sys, tarfile

stage = sys.argv[1]
with open(os.path.join(stage, "manifest.json")) as f:
    base = json.load(f)

variants = []
unsupported = copy.deepcopy(base)
unsupported["exposure_mode"] = "destructive-attacker-mode"
variants.append((sys.argv[2], unsupported))

missing_size = copy.deepcopy(base)
del missing_size["components"]["payload/config.env"]["size_bytes"]
variants.append((sys.argv[3], missing_size))

extra_utility = copy.deepcopy(base)
extra_utility["utilities"]["attacker"] = "example.invalid/tool@sha256:" + ("0" * 64)
variants.append((sys.argv[4], extra_utility))

for output, manifest in variants:
    encoded = json.dumps(manifest).encode()
    with tarfile.open(output, "w:gz") as tar:
        for root, _, files in os.walk(stage):
            for name in files:
                full = os.path.join(root, name)
                rel = os.path.relpath(full, stage)
                if rel == "manifest.json":
                    info = tarfile.TarInfo(rel)
                    info.size = len(encoded)
                    info.mode = 0o600
                    tar.addfile(info, io.BytesIO(encoded))
                else:
                    tar.add(full, arcname=rel)
EOF

# 2. Unsupported modes are never valid local plans or archive modes.
if python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" validate \
  --archive "${UNSUPPORTED_MODE_TAR}" \
  --staging-dir "${TMP_DIR}/extract_unsupported" \
  --expected-project "test-proj" \
  --expected-mode "destructive-attacker-mode" \
  --lock-file "${LOCK_FILE}" >/dev/null 2>&1; then
  echo "FAIL: Unsupported archive/local-plan mode was accepted" >&2
  exit 1
fi
echo "OK: Unsupported mode rejected."

# 3. Component sizes and digests are mandatory.
if python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" validate \
  --archive "${MISSING_SIZE_TAR}" \
  --staging-dir "${TMP_DIR}/extract_missing_size" \
  --expected-project "test-proj" --expected-mode local \
  --lock-file "${LOCK_FILE}" >/dev/null 2>&1; then
  echo "FAIL: Component without size_bytes was accepted" >&2
  exit 1
fi
echo "OK: Missing component size rejected."

# 4. Provenance membership must match the immutable source lock exactly.
if python3 "${SCRIPT_DIR}/lib/buzz-deploy/archive_protocol.py" validate \
  --archive "${EXTRA_UTILITY_TAR}" \
  --staging-dir "${TMP_DIR}/extract_extra_utility" \
  --expected-project "test-proj" --expected-mode local \
  --lock-file "${LOCK_FILE}" >/dev/null 2>&1; then
  echo "FAIL: Manifest with extra utility provenance was accepted" >&2
  exit 1
fi
echo "OK: Extra utility provenance rejected."

# 5. Test traversal attack rejection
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

# 6. Test checksum mismatch rejection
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
