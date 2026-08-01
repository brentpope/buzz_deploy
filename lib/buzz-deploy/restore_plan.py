#!/usr/bin/env python3
"""Build an immutable, local-only restore target plan before archive handling."""

import argparse
import hashlib
import json
import os
import stat
import sys

from archive_protocol import (
    ALLOWED_MODES,
    PROJECT_RE,
    parse_and_validate_config,
    parse_json_strict,
    validate_lock_schema,
)

PLAN_SCHEMA = "buzz-deploy-restore-plan/v1"


def load_regular_file(path, label, allowed_modes=None):
    if not os.path.isfile(path) or os.path.islink(path):
        raise ValueError(f"{label} must be a regular non-symlink file: {path}")
    file_stat = os.stat(path)
    if file_stat.st_uid not in {os.getuid(), 0}:
        raise ValueError(f"{label} has unsafe owner UID {file_stat.st_uid}")
    if allowed_modes is not None and stat.S_IMODE(file_stat.st_mode) not in allowed_modes:
        raise ValueError(f"{label} has unsafe mode {stat.S_IMODE(file_stat.st_mode):04o}")
    with open(path, "rb") as source:
        return source.read()


def parse_state(state_dir):
    state_path = os.path.join(state_dir, "state.env")
    state_bytes = load_regular_file(state_path, "Local deployment state", {0o600, 0o400})
    state = {}
    for line_number, raw_line in enumerate(state_bytes.decode("utf-8").splitlines(), 1):
        if not raw_line or raw_line.startswith("#"):
            continue
        if "=" not in raw_line:
            raise ValueError(f"Local deployment state has invalid line {line_number}")
        key, value = raw_line.split("=", 1)
        if key in state:
            raise ValueError(f"Local deployment state contains duplicate key '{key}'")
        state[key] = value
    expected_keys = {"EXPOSURE_MODE", "PUBLIC_EXPOSURE_ACCEPTED", "INITIALIZED_AT", "SCHEMA_VERSION", "PROJECT_NAME"}
    if set(state) != expected_keys or state.get("SCHEMA_VERSION") != "2":
        raise ValueError("Local deployment state schema is invalid")
    if state["EXPOSURE_MODE"] not in ALLOWED_MODES:
        raise ValueError("Local deployment state exposure mode is invalid")
    if state["PUBLIC_EXPOSURE_ACCEPTED"] not in {"true", "false"}:
        raise ValueError("Local deployment public consent value is invalid")
    return state


def write_plan(path, plan):
    if os.path.lexists(path):
        raise ValueError(f"Restore plan output already exists: {path}")
    parent = os.path.dirname(os.path.abspath(path))
    if not os.path.isdir(parent) or os.path.islink(parent):
        raise ValueError(f"Restore plan parent is invalid: {parent}")
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            json.dump(plan, output, sort_keys=True, indent=2)
            output.write("\n")
    except Exception:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        raise


def build_plan(args):
    if args.mode not in ALLOWED_MODES:
        raise ValueError(f"Unsupported local restore mode: '{args.mode}'")
    if not PROJECT_RE.fullmatch(args.project):
        raise ValueError(f"Invalid local Docker project name: '{args.project}'")

    lock_bytes = load_regular_file(args.expected_lock, "Expected immutable lock", {0o600, 0o400, 0o644})
    lock = parse_json_strict(lock_bytes.decode("utf-8"))
    validate_lock_schema(lock)
    lock_hash = hashlib.sha256(lock_bytes).hexdigest()

    load_regular_file(args.config, "Local deployment configuration", {0o600, 0o400})
    config = parse_and_validate_config(args.config, args.mode, lock)
    state = parse_state(args.state_dir)
    if state["EXPOSURE_MODE"] != args.mode:
        raise ValueError("Local state mode does not match local configuration mode")
    if state["PROJECT_NAME"] != args.project:
        raise ValueError("Local state project identity does not match the requested plan")

    durable_public_consent = state["PUBLIC_EXPOSURE_ACCEPTED"] == "true"
    if args.mode == "public-tls":
        if not durable_public_consent:
            raise ValueError("Public restore requires durable local public-exposure consent")
        if not args.allow_public_exposure:
            raise ValueError("Public restore requires operation-local --allow-public-exposure consent")
    elif args.allow_public_exposure:
        raise ValueError("--allow-public-exposure is invalid for a local-mode restore plan")

    services = ["relay", "postgres", "redis", "minio", "minio-init"]
    volume_keys = ["buzz-postgres-data", "buzz-redis-data", "buzz-minio-data", "buzz-git-data"]
    if args.mode == "public-tls":
        services.append("caddy")
        volume_keys.extend(["buzz-caddy-data", "buzz-caddy-config"])

    with open(args.config, "rb") as config_file:
        config_hash = hashlib.sha256(config_file.read()).hexdigest()

    plan = {
        "schema": PLAN_SCHEMA,
        "project_name": args.project,
        "exposure_mode": args.mode,
        "public_exposure_consent": args.mode == "public-tls",
        "expected_deployment_id": f"sha256:{lock_hash}",
        "expected_lock_sha256": lock_hash,
        "config_sha256": config_hash,
        "services_to_quiesce": services,
        "volumes_to_recreate": [f"{args.project}_{key}" for key in volume_keys],
        "store_parameters": {
            "postgresql": {
                "db": config["POSTGRES_DB"], "user": config["POSTGRES_USER"],
                "major_version": 17, "dump_kind": "custom",
            },
            "redis": {"major_version": 7, "format": "rdb"},
            "minio": {"bucket": config["BUZZ_S3_BUCKET"], "volume_format_version": 1},
            "git": {"volume_format_version": 1},
        },
    }
    if args.mode == "public-tls":
        plan["store_parameters"]["caddy"] = {"volume_format_version": 1}
    write_plan(args.output, plan)


def validate_compatibility(args):
    plan_bytes = load_regular_file(args.plan, "Immutable local RestorePlan", {0o400})
    evidence_bytes = load_regular_file(args.archive_evidence, "Archive evidence", {0o600, 0o400, 0o644})
    config_bytes = load_regular_file(args.current_config, "Current local deployment configuration", {0o600, 0o400})
    plan = parse_json_strict(plan_bytes.decode("utf-8"))
    evidence = parse_json_strict(evidence_bytes.decode("utf-8"))

    expected_plan_keys = {
        "schema", "project_name", "exposure_mode", "public_exposure_consent",
        "expected_deployment_id", "expected_lock_sha256", "config_sha256",
        "services_to_quiesce", "volumes_to_recreate", "store_parameters",
    }
    if set(plan) != expected_plan_keys or plan.get("schema") != PLAN_SCHEMA:
        raise ValueError("Local RestorePlan schema is invalid")
    expected_evidence_keys = {
        "protocol", "project_name", "exposure_mode", "deployment_id",
        "source_lock_sha256", "stores", "components", "staging_dir",
    }
    if set(evidence) != expected_evidence_keys:
        raise ValueError("Archive evidence schema is invalid")
    if evidence["protocol"] != "buzz-deploy-backup/v2":
        raise ValueError("Archive evidence protocol is invalid")
    comparisons = {
        "project_name": "project_name",
        "exposure_mode": "exposure_mode",
        "deployment_id": "expected_deployment_id",
        "source_lock_sha256": "expected_lock_sha256",
        "stores": "store_parameters",
    }
    for evidence_key, plan_key in comparisons.items():
        if evidence[evidence_key] != plan[plan_key]:
            raise ValueError(f"Archive {evidence_key} is incompatible with the local RestorePlan")
    if hashlib.sha256(config_bytes).hexdigest() != plan["config_sha256"]:
        raise ValueError("Local deployment configuration changed after RestorePlan creation")


def main():
    parser = argparse.ArgumentParser(description="Buzz Deploy local restore plan builder")
    subparsers = parser.add_subparsers(dest="command", required=True)
    build = subparsers.add_parser("build")
    build.add_argument("--project", required=True)
    build.add_argument("--mode", required=True)
    build.add_argument("--config", required=True)
    build.add_argument("--state-dir", required=True)
    build.add_argument("--expected-lock", required=True)
    build.add_argument("--output", required=True)
    build.add_argument("--allow-public-exposure", action="store_true")
    compatibility = subparsers.add_parser("validate-compatibility")
    compatibility.add_argument("--plan", required=True)
    compatibility.add_argument("--archive-evidence", required=True)
    compatibility.add_argument("--current-config", required=True)
    args = parser.parse_args()

    try:
        if args.command == "build":
            build_plan(args)
        elif args.command == "validate-compatibility":
            validate_compatibility(args)
    except Exception as error:
        sys.stderr.write(f"RESTORE_PLAN_ERROR: {error}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
