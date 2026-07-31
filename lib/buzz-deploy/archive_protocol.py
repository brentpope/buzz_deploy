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
import stat
import re
from pathlib import Path

PROTOCOL_ID = "buzz-deploy-backup/v2"
PROTOCOL_VERSION = "2.0.0"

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

def validate_archive_structure_and_extract(archive_path, staging_dir, expected_project, expected_mode, lock_path, plan_output_path=None):
    archive_path = os.path.abspath(archive_path)
    staging_dir = os.path.abspath(staging_dir)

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

    expected_commit = lock_data.get("upstream", {}).get("commit")

    # Open outer tar
    try:
        tar = tarfile.open(archive_path, "r:*")
    except Exception as e:
        raise ValueError(f"Failed to open outer tar archive: {e}")

    members = tar.getmembers()
    member_map = {}

    allowed_members = set(LOCAL_REQUIRED_MEMBERS)
    if expected_mode == "public-tls":
        allowed_members.update(PUBLIC_CADDY_MEMBERS)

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
            continue

        if norm_name in member_map:
            raise ValueError(f"Archive contains duplicate member: '{norm_name}'")

        if norm_name not in allowed_members:
            raise ValueError(f"Archive contains unallowed or unexpected outer member: '{norm_name}'")

        member_map[norm_name] = m

    # Check for missing required members
    for req in LOCAL_REQUIRED_MEMBERS:
        if req not in member_map:
            raise ValueError(f"Archive is missing required member: '{req}'")

    if expected_mode == "local":
        for cad in PUBLIC_CADDY_MEMBERS:
            if cad in member_map:
                raise ValueError(f"Local archive contains forbidden public member: '{cad}'")

    elif expected_mode == "public-tls":
        for cad in PUBLIC_CADDY_MEMBERS:
            if cad not in member_map:
                raise ValueError(f"Public archive is missing required public member: '{cad}'")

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

    # Validate manifest fields
    if manifest.get("protocol") != PROTOCOL_ID:
        raise ValueError(f"Invalid manifest protocol: '{manifest.get('protocol')}'")
    if manifest.get("protocol_version") != PROTOCOL_VERSION:
        raise ValueError(f"Invalid manifest protocol_version: '{manifest.get('protocol_version')}'")
    if manifest.get("project_name") != expected_project:
        raise ValueError(f"Archive project_name '{manifest.get('project_name')}' does not match expected '{expected_project}'")
    if manifest.get("exposure_mode") != expected_mode:
        raise ValueError(f"Archive exposure_mode '{manifest.get('exposure_mode')}' does not match expected '{expected_mode}'")
    if manifest.get("upstream_commit") != expected_commit:
        raise ValueError(f"Archive upstream_commit '{manifest.get('upstream_commit')}' does not match expected lock commit '{expected_commit}'")
    if manifest.get("source_lock_sha256") != expected_lock_hash:
        raise ValueError(f"Archive source_lock_sha256 mismatch with current lock")

    components = manifest.get("components")
    if not isinstance(components, dict):
        raise ValueError("Manifest components must be a dictionary")

    # Check disk capacity in staging dir
    for comp_path, comp_info in components.items():
        if not isinstance(comp_info, dict):
            raise ValueError(f"Component info for '{comp_path}' must be a dict")
        size = comp_info.get("size_bytes", 0)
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
        decl_size = comp_info.get("size_bytes")
        decl_sha = comp_info.get("sha256")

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
                if decl_size is not None and read_bytes > decl_size:
                    raise ValueError(f"Decompression overrun for '{rel_path}': read {read_bytes} > declared {decl_size}")
                hasher.update(chunk)
                out_f.write(chunk)

        if decl_size is not None and read_bytes != decl_size:
            raise ValueError(f"Size mismatch for '{rel_path}': read {read_bytes}, declared {decl_size}")

        actual_sha = hasher.hexdigest()
        if decl_sha and actual_sha != decl_sha:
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

    # Validate config.env
    env_path = os.path.join(staging_dir, "payload/config.env")
    with open(env_path, "r", encoding="utf-8") as f:
        for line_num, line in enumerate(f, 1):
            line_str = line.strip()
            if not line_str or line_str.startswith("#"):
                continue
            if "=" not in line_str:
                raise ValueError(f"payload/config.env has invalid syntax on line {line_num}")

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
        services = ["relay", "postgres", "redis", "minio", "minio-init"]
        volumes = [f"{expected_project}_buzz-postgres-data", f"{expected_project}_buzz-redis-data", f"{expected_project}_buzz-minio-data", f"{expected_project}_buzz-git-data"]
        if expected_mode == "public-tls":
            services.append("caddy")
            volumes.extend([f"{expected_project}_buzz-caddy-data", f"{expected_project}_buzz-caddy-config"])

        plan_data = {
            "protocol": PROTOCOL_ID,
            "project_name": expected_project,
            "exposure_mode": expected_mode,
            "containers_to_quiesce": services,
            "volumes_to_recreate": volumes,
            "staging_dir": staging_dir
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
    required_members = set(LOCAL_REQUIRED_MEMBERS)
    if expected_mode == "public-tls":
        required_members.update(PUBLIC_CADDY_MEMBERS)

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
    except Exception as e:
        sys.stderr.write(f"ARCHIVE_PROTOCOL_ERROR: {e}\n")
        sys.exit(1)

if __name__ == "__main__":
    main()
