#!/usr/bin/env python3
"""
lib/buzz-deploy/archive_protocol.py - Recovery archive protocol v2 validator and builder
"""

import sys
import os
import json
import tarfile
import hashlib
import shutil
import argparse
import re

PROTOCOL_ID = "buzz-deploy-backup/v2"
PROTOCOL_VERSION = "2.0.0"
ALLOWED_MODES = {"local", "public-tls"}
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
PROJECT_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,62}$")

EXPECTED_IMAGES = {"relay", "postgres", "redis", "minio", "minio-init", "caddy"}
EXPECTED_UTILITIES = {"filesystem", "minio_client"}
EXPECTED_PLATFORMS = {"linux/amd64", "linux/arm64"}
EXPECTED_FILES = {
    "deploy/compose/.env.example",
    "deploy/compose/Caddyfile",
    "deploy/compose/README.upstream.md",
    "deploy/compose/compose.caddy.yml",
    "deploy/compose/compose.yml",
    "deploy/compose/run.upstream.sh",
}
FILESYSTEM_CAPABILITIES = {
    "sh", "tar", "sha256sum", "mkdir", "cp", "rm", "install", "chown", "chmod",
    "preserve_ownership_mode",
}
MINIO_CLIENT_CAPABILITIES = {"sh", "sed", "mc"}

LOCAL_REQUIRED_MEMBERS = {
    "manifest.json",
    "metadata/source-lock.json",
    "metadata/minio-inventory.json",
    "metadata/git-inventory.json",
    "payload/config.env",
    "payload/postgresql.dump",
    "payload/redis.rdb",
    "payload/minio.objects.tar",
    "payload/git.volume.tar",
}

PUBLIC_CADDY_MEMBERS = {
    "metadata/caddy-data-inventory.json",
    "metadata/caddy-config-inventory.json",
    "payload/caddy-data.volume.tar",
    "payload/caddy-config.volume.tar",
}

COMPONENT_MEDIA_TYPES = {
    "metadata/source-lock.json": "application/json",
    "metadata/minio-inventory.json": "application/json",
    "metadata/git-inventory.json": "application/json",
    "payload/config.env": "text/plain",
    "payload/postgresql.dump": "application/vnd.postgresql.custom",
    "payload/redis.rdb": "application/x-redis-rdb",
    "payload/minio.objects.tar": "application/x-tar",
    "payload/git.volume.tar": "application/x-tar",
    "metadata/caddy-data-inventory.json": "application/json",
    "metadata/caddy-config-inventory.json": "application/json",
    "payload/caddy-data.volume.tar": "application/x-tar",
    "payload/caddy-config.volume.tar": "application/x-tar",
}

MANIFEST_KEYS = {
    "protocol", "protocol_version", "created_at", "wrapper_version",
    "project_name", "exposure_mode", "deployment_id", "upstream_commit",
    "source_lock_sha256", "images", "utilities", "stores", "components",
}

ALLOWED_CONFIG_KEYS = {
    "BUZZ_IMAGE", "EXPOSURE_MODE", "BUZZ_HTTP_PORT", "CADDY_HTTP_PORT",
    "CADDY_HTTPS_PORT", "BUZZ_DOMAIN", "RELAY_URL", "BUZZ_MEDIA_BASE_URL",
    "BUZZ_MEDIA_SERVER_DOMAIN", "BUZZ_CORS_ORIGINS",
    "BUZZ_REQUIRE_AUTH_TOKEN", "BUZZ_REQUIRE_RELAY_MEMBERSHIP",
    "BUZZ_AUTO_MIGRATE", "BUZZ_GIT_CONFORMANCE_PROBE", "RELAY_OWNER_PUBKEY",
    "BUZZ_RELAY_PRIVATE_KEY", "BUZZ_GIT_HOOK_HMAC_SECRET", "POSTGRES_USER",
    "POSTGRES_DB", "POSTGRES_PASSWORD", "REDIS_PASSWORD",
    "BUZZ_S3_ACCESS_KEY", "BUZZ_S3_SECRET_KEY", "BUZZ_S3_BUCKET",
}
REQUIRED_CONFIG_KEYS = {
    "BUZZ_IMAGE", "EXPOSURE_MODE", "RELAY_OWNER_PUBKEY",
    "BUZZ_RELAY_PRIVATE_KEY", "BUZZ_GIT_HOOK_HMAC_SECRET", "POSTGRES_USER",
    "POSTGRES_DB", "POSTGRES_PASSWORD", "REDIS_PASSWORD",
    "BUZZ_S3_ACCESS_KEY", "BUZZ_S3_SECRET_KEY", "BUZZ_S3_BUCKET",
}

def strict_json_pairs_hook(pairs):
    res = {}
    for k, v in pairs:
        if k in res:
            raise ValueError(f"Duplicate key in JSON: '{k}'")
        res[k] = v
    return res

def parse_json_strict(text):
    return json.loads(text, object_pairs_hook=strict_json_pairs_hook)

def is_safe_relpath(path_str):
    if not path_str or path_str.startswith("/") or path_str.startswith("\\"):
        return False
    if ".." in path_str.split("/") or ".." in path_str.split("\\"):
        return False
    # Forbid control characters
    for ch in path_str:
        if ord(ch) < 32 or ord(ch) == 127:
            return False
    return True


def require_exact_keys(value, expected, label):
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be an object")
    actual = set(value)
    if actual != set(expected):
        missing = sorted(set(expected) - actual)
        extra = sorted(actual - set(expected))
        raise ValueError(f"{label} membership mismatch; missing={missing}, extra={extra}")


def require_int(value, label, minimum=0):
    if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
        raise ValueError(f"{label} must be an integer >= {minimum}")


def validate_lock_schema(lock):
    require_exact_keys(lock, {"schema", "upstream", "images", "utilities", "files"}, "source lock")
    if lock["schema"] != 2:
        raise ValueError("Source lock schema must be exactly 2")
    require_exact_keys(lock["upstream"], {"repository", "commit", "release", "reviewed_at"}, "source lock upstream")
    if not re.fullmatch(r"[0-9a-f]{40}", lock["upstream"].get("commit", "")):
        raise ValueError("Source lock upstream commit is invalid")

    require_exact_keys(lock["images"], EXPECTED_IMAGES, "source lock images")
    for name, details in lock["images"].items():
        require_exact_keys(details, {"source", "runtime", "platforms"}, f"source lock image {name}")
        if not isinstance(details["source"], str) or not details["source"]:
            raise ValueError(f"Source lock image {name} source is invalid")
        if not isinstance(details["runtime"], str) or not re.search(r"@sha256:[0-9a-f]{64}$", details["runtime"]):
            raise ValueError(f"Source lock image {name} runtime is not digest pinned")
        if not isinstance(details["platforms"], list) or set(details["platforms"]) != EXPECTED_PLATFORMS or len(details["platforms"]) != 2:
            raise ValueError(f"Source lock image {name} platform membership is invalid")

    require_exact_keys(lock["utilities"], EXPECTED_UTILITIES, "source lock utilities")
    for name, details in lock["utilities"].items():
        expected_keys = {"source", "runtime", "platforms"}
        expected_keys.update({"capability_version", "capabilities"})
        require_exact_keys(details, expected_keys, f"source lock utility {name}")
        if not isinstance(details["runtime"], str) or not re.search(r"@sha256:[0-9a-f]{64}$", details["runtime"]):
            raise ValueError(f"Source lock utility {name} runtime is not digest pinned")
        if not isinstance(details["platforms"], list) or set(details["platforms"]) != EXPECTED_PLATFORMS or len(details["platforms"]) != 2:
            raise ValueError(f"Source lock utility {name} platform membership is invalid")
    fs_utility = lock["utilities"]["filesystem"]
    if fs_utility["capability_version"] != 1:
        raise ValueError("Filesystem utility capability_version must be exactly 1")
    if not isinstance(fs_utility["capabilities"], list) or set(fs_utility["capabilities"]) != FILESYSTEM_CAPABILITIES or len(fs_utility["capabilities"]) != len(FILESYSTEM_CAPABILITIES):
        raise ValueError("Filesystem utility capability membership is invalid")
    minio_utility = lock["utilities"]["minio_client"]
    if minio_utility["capability_version"] != 1:
        raise ValueError("MinIO client capability_version must be exactly 1")
    if not isinstance(minio_utility["capabilities"], list) or set(minio_utility["capabilities"]) != MINIO_CLIENT_CAPABILITIES or len(minio_utility["capabilities"]) != len(MINIO_CLIENT_CAPABILITIES):
        raise ValueError("MinIO client capability membership is invalid")

    if not isinstance(lock["files"], list) or len(lock["files"]) != len(EXPECTED_FILES):
        raise ValueError("Source lock files membership is invalid")
    destinations = set()
    for index, entry in enumerate(lock["files"]):
        require_exact_keys(entry, {"source", "destination", "sha256"}, f"source lock file {index}")
        if not all(isinstance(entry[key], str) and entry[key] for key in ("source", "destination")):
            raise ValueError(f"Source lock file {index} path is invalid")
        if not isinstance(entry["sha256"], str) or not SHA256_RE.fullmatch(entry["sha256"]):
            raise ValueError(f"Source lock file {index} hash is invalid")
        destinations.add(entry["destination"])
    if destinations != EXPECTED_FILES:
        raise ValueError("Source lock file destination membership is invalid")


def expected_members_for_mode(mode):
    if mode not in ALLOWED_MODES:
        raise ValueError(f"Unsupported exposure mode: '{mode}'")
    members = set(LOCAL_REQUIRED_MEMBERS)
    if mode == "public-tls":
        members.update(PUBLIC_CADDY_MEMBERS)
    return members


def expected_stores_for_mode(mode, config):
    stores = {
        "postgresql": {
            "db": config["POSTGRES_DB"], "user": config["POSTGRES_USER"],
            "major_version": 17, "dump_kind": "custom",
        },
        "redis": {"major_version": 7, "format": "rdb"},
        "minio": {"volume_format_version": 1, "bucket": config["BUZZ_S3_BUCKET"]},
        "git": {"volume_format_version": 1},
    }
    if mode == "public-tls":
        stores["caddy"] = {"volume_format_version": 1}
    return stores


def parse_and_validate_config(path, expected_mode, lock):
    config = {}
    with open(path, "r", encoding="utf-8") as config_file:
        for line_number, raw_line in enumerate(config_file, 1):
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if "=" not in line:
                raise ValueError(f"payload/config.env has invalid syntax on line {line_number}")
            key, value = line.split("=", 1)
            if key not in ALLOWED_CONFIG_KEYS:
                raise ValueError(f"payload/config.env contains unknown key '{key}'")
            if key in config:
                raise ValueError(f"payload/config.env contains duplicate key '{key}'")
            if value[:1] in {'\"', "'"} and value[-1:] == value[:1]:
                value = value[1:-1]
            if any(character in value for character in "$`;|&<>"):
                raise ValueError(f"payload/config.env contains unsafe value for '{key}'")
            config[key] = value

    missing = sorted(key for key in REQUIRED_CONFIG_KEYS if not config.get(key))
    if missing:
        raise ValueError(f"payload/config.env is missing mandatory keys: {missing}")
    if config["EXPOSURE_MODE"] != expected_mode:
        raise ValueError("payload/config.env exposure mode does not match the local restore plan")
    if config["BUZZ_IMAGE"] != lock["images"]["relay"]["runtime"]:
        raise ValueError("payload/config.env BUZZ_IMAGE does not match source lock")
    for boolean_key in ("BUZZ_REQUIRE_AUTH_TOKEN", "BUZZ_REQUIRE_RELAY_MEMBERSHIP", "BUZZ_AUTO_MIGRATE", "BUZZ_GIT_CONFORMANCE_PROBE"):
        if config.get(boolean_key) not in {"true", "false"}:
            raise ValueError(f"payload/config.env {boolean_key} must be true or false")
    if config.get("BUZZ_REQUIRE_AUTH_TOKEN") != "true" or config.get("BUZZ_REQUIRE_RELAY_MEMBERSHIP") != "true":
        raise ValueError("payload/config.env must retain closed-relay enforcement")

    for port_key in ("BUZZ_HTTP_PORT", "CADDY_HTTP_PORT", "CADDY_HTTPS_PORT"):
        if port_key in config:
            try:
                port = int(config[port_key])
            except ValueError as error:
                raise ValueError(f"payload/config.env {port_key} is not an integer") from error
            if not 1 <= port <= 65535:
                raise ValueError(f"payload/config.env {port_key} is outside 1..65535")

    if expected_mode == "local":
        port = config.get("BUZZ_HTTP_PORT", "3000")
        expected_values = {
            "BUZZ_DOMAIN": "127.0.0.1",
            "RELAY_URL": f"ws://127.0.0.1:{port}",
            "BUZZ_MEDIA_BASE_URL": f"http://127.0.0.1:{port}/media",
            "BUZZ_MEDIA_SERVER_DOMAIN": "127.0.0.1",
            "BUZZ_CORS_ORIGINS": f"http://127.0.0.1:{port},http://localhost:{port}",
        }
    else:
        domain = config.get("BUZZ_DOMAIN", "")
        if not re.fullmatch(r"[A-Za-z0-9.-]+\.[A-Za-z]{2,}", domain):
            raise ValueError("payload/config.env public-tls domain is invalid")
        https_port = config.get("CADDY_HTTPS_PORT", "443")
        suffix = "" if https_port == "443" else f":{https_port}"
        expected_values = {
            "RELAY_URL": f"wss://{domain}{suffix}",
            "BUZZ_MEDIA_BASE_URL": f"https://{domain}{suffix}/media",
            "BUZZ_MEDIA_SERVER_DOMAIN": domain,
            "BUZZ_CORS_ORIGINS": f"https://{domain}{suffix}",
        }
    for key, expected in expected_values.items():
        if config.get(key) != expected:
            raise ValueError(f"payload/config.env {key} does not match the {expected_mode} topology")
    return config


def load_inventory(path, label):
    try:
        with open(path, "r", encoding="utf-8") as inventory_file:
            return parse_json_strict(inventory_file.read())
    except Exception as error:
        raise ValueError(f"Invalid {label}: {error}") from error


def validate_inventories(staging_dir, mode, stores):
    minio = load_inventory(os.path.join(staging_dir, "metadata/minio-inventory.json"), "MinIO inventory")
    require_exact_keys(minio, {"bucket", "versioning", "retention", "encryption", "object_count", "total_bytes", "objects"}, "MinIO inventory")
    if minio["bucket"] != stores["minio"]["bucket"]:
        raise ValueError("MinIO inventory bucket does not match store schema")
    if any(not isinstance(minio[key], bool) for key in ("versioning", "retention", "encryption")):
        raise ValueError("MinIO inventory feature flags must be booleans")
    require_int(minio["object_count"], "MinIO inventory object_count")
    require_int(minio["total_bytes"], "MinIO inventory total_bytes")
    if not isinstance(minio["objects"], list):
        raise ValueError("MinIO inventory objects must be an array")
    total_bytes = 0
    keys = set()
    for index, item in enumerate(minio["objects"]):
        require_exact_keys(item, {"key", "size_bytes", "sha256"}, f"MinIO inventory object {index}")
        if not isinstance(item["key"], str) or not is_safe_relpath(item["key"]) or item["key"] in keys:
            raise ValueError(f"MinIO inventory object {index} key is invalid or duplicate")
        keys.add(item["key"])
        require_int(item["size_bytes"], f"MinIO inventory object {index} size_bytes")
        if not isinstance(item["sha256"], str) or not SHA256_RE.fullmatch(item["sha256"]):
            raise ValueError(f"MinIO inventory object {index} hash is invalid")
        total_bytes += item["size_bytes"]
    if minio["object_count"] != len(minio["objects"]) or minio["total_bytes"] != total_bytes:
        raise ValueError("MinIO inventory aggregate counts do not match objects")

    git = load_inventory(os.path.join(staging_dir, "metadata/git-inventory.json"), "Git inventory")
    require_exact_keys(git, {"volume_format_version", "entry_count", "entries"}, "Git inventory")
    if git["volume_format_version"] != 1 or not isinstance(git["entries"], list):
        raise ValueError("Git inventory schema is invalid")
    require_int(git["entry_count"], "Git inventory entry_count")
    for index, item in enumerate(git["entries"]):
        require_exact_keys(item, {"name", "size", "mode", "isdir"}, f"Git inventory entry {index}")
        if not isinstance(item["name"], str) or not is_safe_relpath(item["name"]):
            raise ValueError(f"Git inventory entry {index} path is invalid")
        require_int(item["size"], f"Git inventory entry {index} size")
        require_int(item["mode"], f"Git inventory entry {index} mode")
        if not isinstance(item["isdir"], bool):
            raise ValueError(f"Git inventory entry {index} isdir must be boolean")
    if git["entry_count"] != len(git["entries"]):
        raise ValueError("Git inventory entry_count does not match entries")

    if mode == "public-tls":
        for name in ("caddy-data", "caddy-config"):
            inventory = load_inventory(os.path.join(staging_dir, f"metadata/{name}-inventory.json"), f"{name} inventory")
            require_exact_keys(inventory, {"volume_format_version"}, f"{name} inventory")
            if inventory["volume_format_version"] != 1:
                raise ValueError(f"{name} inventory version is unsupported")

def validate_archive_structure_and_extract(archive_path, staging_dir, expected_project, expected_mode, lock_path, plan_output_path=None):
    archive_path = os.path.abspath(archive_path)
    staging_dir = os.path.abspath(staging_dir)

    if expected_mode not in ALLOWED_MODES:
        raise ValueError(f"Unsupported expected exposure mode: '{expected_mode}'")
    if not isinstance(expected_project, str) or not PROJECT_RE.fullmatch(expected_project):
        raise ValueError(f"Expected project name is invalid: '{expected_project}'")

    if not os.path.exists(archive_path):
        raise ValueError(f"Archive file does not exist: {archive_path}")
    if os.path.islink(archive_path):
        raise ValueError(f"Archive file must not be a symlink: {archive_path}")
    if not os.path.isfile(archive_path):
        raise ValueError(f"Archive path is not a regular file: {archive_path}")

    # Load active lock file to verify source lock identity
    if not os.path.exists(lock_path) or os.path.islink(lock_path):
        raise ValueError(f"Lock file missing or invalid: {lock_path}")
    with open(lock_path, "rb") as f:
        lock_bytes = f.read()
        expected_lock_hash = hashlib.sha256(lock_bytes).hexdigest()
        lock_data = parse_json_strict(lock_bytes.decode("utf-8"))
    validate_lock_schema(lock_data)

    expected_commit = lock_data.get("upstream", {}).get("commit")

    # Open outer tar
    try:
        tar = tarfile.open(archive_path, "r:*")
    except Exception as e:
        raise ValueError(f"Failed to open outer tar archive: {e}")

    members = tar.getmembers()
    member_map = {}

    allowed_members = expected_members_for_mode(expected_mode)

    total_declared_bytes = 0

    for m in members:
        # Check type
        if m.islnk() or m.issym():
            raise ValueError(f"Archive contains forbidden link member: '{m.name}'")
        if m.isdev() or m.isfifo() or m.ischr() or m.isblk():
            raise ValueError(f"Archive contains forbidden device/fifo member: '{m.name}'")
        if not (m.isreg() or m.isdir()):
            raise ValueError(f"Archive contains unsupported member type for: '{m.name}'")

        # Forbid setuid/setgid
        if m.mode & 0o6000 != 0:
            raise ValueError(f"Archive member has setuid/setgid bits set: '{m.name}'")

        norm_name = os.path.normpath(m.name).replace("\\", "/")
        if not is_safe_relpath(norm_name):
            raise ValueError(f"Archive member has unsafe or traversal path: '{m.name}'")

        if m.isdir():
            if norm_name not in {"metadata", "payload"}:
                raise ValueError(f"Archive contains unexpected directory: '{norm_name}'")
            continue

        if norm_name in member_map:
            raise ValueError(f"Archive contains duplicate member: '{norm_name}'")

        if norm_name not in allowed_members:
            raise ValueError(f"Archive contains unallowed or unexpected outer member: '{norm_name}'")

        member_map[norm_name] = m

    if set(member_map) != allowed_members:
        missing = sorted(allowed_members - set(member_map))
        extra = sorted(set(member_map) - allowed_members)
        raise ValueError(f"Archive member set mismatch; missing={missing}, extra={extra}")

    # Step 1: Read and parse manifest.json first
    manifest_info = member_map["manifest.json"]
    manifest_fp = tar.extractfile(manifest_info)
    if manifest_fp is None:
        raise ValueError("Failed to extract manifest.json")
    manifest_bytes = manifest_fp.read()
    try:
        manifest = parse_json_strict(manifest_bytes.decode("utf-8"))
    except Exception as e:
        raise ValueError(f"Failed to parse manifest.json: {e}")

    # Validate exact manifest and immutable provenance fields.
    require_exact_keys(manifest, MANIFEST_KEYS, "manifest")
    if manifest.get("protocol") != PROTOCOL_ID:
        raise ValueError(f"Invalid manifest protocol: '{manifest.get('protocol')}'")
    if manifest.get("protocol_version") != PROTOCOL_VERSION:
        raise ValueError(f"Invalid manifest protocol_version: '{manifest.get('protocol_version')}'")
    if manifest.get("project_name") != expected_project:
        raise ValueError(f"Archive project_name '{manifest.get('project_name')}' does not match expected '{expected_project}'")
    if manifest.get("exposure_mode") != expected_mode:
        raise ValueError(f"Archive exposure_mode '{manifest.get('exposure_mode')}' does not match expected '{expected_mode}'")
    if manifest.get("deployment_id") != f"sha256:{expected_lock_hash}":
        raise ValueError("Archive deployment_id does not match the expected immutable lock")
    if manifest.get("upstream_commit") != expected_commit:
        raise ValueError(f"Archive upstream_commit '{manifest.get('upstream_commit')}' does not match expected lock commit '{expected_commit}'")
    if manifest.get("source_lock_sha256") != expected_lock_hash:
        raise ValueError(f"Archive source_lock_sha256 mismatch with current lock")
    if not isinstance(manifest.get("created_at"), str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", manifest["created_at"]):
        raise ValueError("Manifest created_at must be an RFC3339 UTC second timestamp")
    if not isinstance(manifest.get("wrapper_version"), str) or not re.fullmatch(r"\d+\.\d+\.\d+", manifest["wrapper_version"]):
        raise ValueError("Manifest wrapper_version must be a semantic version")

    expected_images = {name: details["runtime"] for name, details in lock_data["images"].items()}
    expected_utilities = {name: details["runtime"] for name, details in lock_data["utilities"].items()}
    if manifest.get("images") != expected_images:
        raise ValueError("Manifest image provenance does not exactly match the expected lock")
    if manifest.get("utilities") != expected_utilities:
        raise ValueError("Manifest utility provenance does not exactly match the expected lock")

    components = manifest.get("components")
    expected_components = allowed_members - {"manifest.json"}
    require_exact_keys(components, expected_components, "manifest components")

    # Check disk capacity in staging dir
    for comp_path, comp_info in components.items():
        require_exact_keys(comp_info, {"media_type", "size_bytes", "sha256"}, f"component {comp_path}")
        size = comp_info["size_bytes"]
        require_int(size, f"component {comp_path} size_bytes")
        if not isinstance(comp_info["sha256"], str) or not SHA256_RE.fullmatch(comp_info["sha256"]):
            raise ValueError(f"Component '{comp_path}' sha256 must be exactly 64 lowercase hex characters")
        if comp_info["media_type"] != COMPONENT_MEDIA_TYPES[comp_path]:
            raise ValueError(f"Component '{comp_path}' media_type is invalid")
        if member_map[comp_path].size != size:
            raise ValueError(f"Archive member size for '{comp_path}' does not match manifest")
        total_declared_bytes += size

    free_space = shutil.disk_usage(os.path.dirname(staging_dir)).free
    if free_space < total_declared_bytes * 2:
        raise ValueError(f"Insufficient staging disk space: available {free_space} bytes, required {total_declared_bytes * 2} bytes")

    # Step 2: Stream extract all members into staging_dir with strict size & sha256 checking
    os.makedirs(staging_dir, exist_ok=True)

    for rel_path, comp_info in components.items():
        if rel_path not in member_map:
            raise ValueError(f"Manifest component '{rel_path}' missing from archive")
        m_info = member_map[rel_path]
        decl_size = comp_info["size_bytes"]
        decl_sha = comp_info["sha256"]

        out_dest = os.path.join(staging_dir, rel_path)
        os.makedirs(os.path.dirname(out_dest), exist_ok=True)

        fp = tar.extractfile(m_info)
        if fp is None:
            raise ValueError(f"Failed to read archive member: '{rel_path}'")

        hasher = hashlib.sha256()
        read_bytes = 0
        with open(out_dest, "wb") as out_f:
            while True:
                chunk = fp.read(65536)
                if not chunk:
                    break
                read_bytes += len(chunk)
                if read_bytes > decl_size:
                    raise ValueError(f"Decompression overrun for '{rel_path}': read {read_bytes} > declared {decl_size}")
                hasher.update(chunk)
                out_f.write(chunk)

        if read_bytes != decl_size:
            raise ValueError(f"Size mismatch for '{rel_path}': read {read_bytes}, declared {decl_size}")

        actual_sha = hasher.hexdigest()
        if actual_sha != decl_sha:
            raise ValueError(f"SHA-256 checksum mismatch for '{rel_path}': actual {actual_sha}, declared {decl_sha}")

        os.chmod(out_dest, 0o600)

    tar.close()

    # Verify metadata/source-lock.json matches current lock
    staged_lock = os.path.join(staging_dir, "metadata/source-lock.json")
    with open(staged_lock, "rb") as f:
        if hashlib.sha256(f.read()).hexdigest() != expected_lock_hash:
            raise ValueError("Staged metadata/source-lock.json does not match active lock")

    # Step 3: Validate store-native payload headers & inner tars
    # PostgreSQL dump check
    pg_dump_path = os.path.join(staging_dir, "payload/postgresql.dump")
    with open(pg_dump_path, "rb") as f:
        header = f.read(5)
        if header != b"PGDMP":
            raise ValueError("payload/postgresql.dump is not a valid PostgreSQL custom dump (missing PGDMP header)")

    # Redis RDB check
    redis_rdb_path = os.path.join(staging_dir, "payload/redis.rdb")
    with open(redis_rdb_path, "rb") as f:
        header = f.read(5)
        if header != b"REDIS":
            raise ValueError("payload/redis.rdb is not a valid Redis RDB snapshot (missing REDIS header)")

    # Validate config and exact store compatibility before any caller can use
    # the extracted data for a destructive operation.
    env_path = os.path.join(staging_dir, "payload/config.env")
    config = parse_and_validate_config(env_path, expected_mode, lock_data)
    expected_stores = expected_stores_for_mode(expected_mode, config)
    if manifest.get("stores") != expected_stores:
        raise ValueError("Manifest store schema is incompatible with the validated configuration")
    validate_inventories(staging_dir, expected_mode, expected_stores)

    # Inspect inner filesystem tars: minio.objects.tar, git.volume.tar
    inner_tars = ["payload/minio.objects.tar", "payload/git.volume.tar"]
    if expected_mode == "public-tls":
        inner_tars.extend(["payload/caddy-data.volume.tar", "payload/caddy-config.volume.tar"])

    for inner_rel in inner_tars:
        inner_path = os.path.join(staging_dir, inner_rel)
        try:
            it = tarfile.open(inner_path, "r:*")
            for im in it.getmembers():
                if im.islnk() or im.issym() or im.isdev() or im.isfifo():
                    raise ValueError(f"Inner archive '{inner_rel}' contains forbidden link/device: '{im.name}'")
                if im.mode & 0o6000 != 0:
                    raise ValueError(f"Inner archive '{inner_rel}' has setuid/setgid bits: '{im.name}'")
                in_norm = os.path.normpath(im.name).replace("\\", "/")
                if not is_safe_relpath(in_norm):
                    raise ValueError(f"Inner archive '{inner_rel}' contains unsafe path: '{im.name}'")
            it.close()
        except Exception as e:
            raise ValueError(f"Failed inner tar inspection for '{inner_rel}': {e}")

    # Step 4: Write execution plan if requested
    if plan_output_path:
        # This is archive evidence only. Destructive targets belong exclusively
        # to the separately built local RestorePlan.
        plan_data = {
            "protocol": PROTOCOL_ID,
            "project_name": expected_project,
            "exposure_mode": expected_mode,
            "deployment_id": manifest["deployment_id"],
            "source_lock_sha256": expected_lock_hash,
            "stores": expected_stores,
            "components": sorted(expected_components),
            "staging_dir": staging_dir,
        }
        with open(plan_output_path, "w", encoding="utf-8") as f:
            json.dump(plan_data, f, indent=2)

    return True

def create_archive_from_staging(staging_dir, output_archive_path):
    staging_dir = os.path.abspath(staging_dir)
    output_archive_path = os.path.abspath(output_archive_path)

    if not os.path.exists(staging_dir):
        raise ValueError(f"Staging directory does not exist: {staging_dir}")

    manifest_path = os.path.join(staging_dir, "manifest.json")
    if not os.path.exists(manifest_path):
        raise ValueError("manifest.json missing in staging directory")

    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest = parse_json_strict(f.read())

    expected_mode = manifest.get("exposure_mode")
    required_members = expected_members_for_mode(expected_mode)
    require_exact_keys(manifest, MANIFEST_KEYS, "manifest")
    require_exact_keys(manifest.get("components"), required_members - {"manifest.json"}, "manifest components")

    # Verify all required files exist in staging dir
    for rel in required_members:
        st_path = os.path.join(staging_dir, rel)
        if not os.path.isfile(st_path):
            raise ValueError(f"Missing staging file for creation: '{rel}'")

    os.makedirs(os.path.dirname(output_archive_path), exist_ok=True)
    tmp_archive = output_archive_path + ".tmp"

    with tarfile.open(tmp_archive, "w:gz") as tar:
        for rel in sorted(required_members):
            st_path = os.path.join(staging_dir, rel)
            tar.add(st_path, arcname=rel, recursive=False)

    os.chmod(tmp_archive, 0o600)
    os.rename(tmp_archive, output_archive_path)
    return True

def main():
    parser = argparse.ArgumentParser(description="Buzz Deploy Archive Protocol v2 Tool")
    subparsers = parser.add_subparsers(dest="command", required=True)

    val_parser = subparsers.add_parser("validate")
    val_parser.add_argument("--archive", required=True, help="Path to archive file")
    val_parser.add_argument("--staging-dir", required=True, help="Directory for isolated preflight extraction")
    val_parser.add_argument("--expected-project", required=True, help="Expected project name")
    val_parser.add_argument("--expected-mode", required=True, help="Expected exposure mode")
    val_parser.add_argument("--lock-file", required=True, help="Path to current upstream.lock.json")
    val_parser.add_argument("--output-plan", required=False, help="Path to write restore plan JSON")

    create_parser = subparsers.add_parser("create")
    create_parser.add_argument("--staging-dir", required=True, help="Directory containing staged payload & metadata")
    create_parser.add_argument("--output-archive", required=True, help="Path to destination archive file")

    lock_parser = subparsers.add_parser("validate-lock")
    lock_parser.add_argument("--lock-file", required=True, help="Path to immutable lock file")

    args = parser.parse_args()

    try:
        if args.command == "validate":
            validate_archive_structure_and_extract(
                args.archive,
                args.staging_dir,
                args.expected_project,
                args.expected_mode,
                args.lock_file,
                args.output_plan
            )
            print("VALIDATION_SUCCESS")
            sys.exit(0)
        elif args.command == "create":
            create_archive_from_staging(args.staging_dir, args.output_archive)
            print("CREATE_SUCCESS")
            sys.exit(0)
        elif args.command == "validate-lock":
            with open(args.lock_file, "rb") as lock_source:
                lock_bytes = lock_source.read()
            validate_lock_schema(parse_json_strict(lock_bytes.decode("utf-8")))
            print("LOCK_VALIDATION_SUCCESS")
            sys.exit(0)
    except Exception as e:
        sys.stderr.write(f"ARCHIVE_PROTOCOL_ERROR: {e}\n")
        sys.exit(1)

if __name__ == "__main__":
    main()
