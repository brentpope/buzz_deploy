# Testing and Quality Assurance Guide

This document describes the test architecture and preflight verification gates for `buzz-deploy`.

## Overview

`buzz-deploy` uses a multi-tier testing strategy to ensure deployment safety, immutable vendor contracts, store recovery fidelity, and zero-mutation archive verification.

## Test Tiers

### 1. Static and Contract Suite (`./tests/run-static.sh`)

- **Bash Syntax & Linting**: Validates script syntax (`bash -n`) across all CLI modules and test helpers.
- **Upstream Bundle Contracts**: Verifies that all 6 vendored upstream files in `deploy/compose/` match their byte-identical SHA-256 hashes locked at commit `c9aa55505c544c608ff71648bbfd21b235637f19`.
- **Lock File Contracts**: Enforces `deploy/upstream.lock.json` schema v2, ensuring only valid Compose services appear in `images` and digest-pinned utility images appear in `utilities`.
- **Compose Topology Contracts**: Renders both `local` and `public-tls` Compose models and asserts `helper` is absent from all service sets.
- **Unit Suite**: Exercises `utility_runner.sh`, `archive_protocol.py`, `lifecycle.sh`, `doctor.sh`, `backup.sh`, `restore.sh`, `upgrade.sh`, and `env.sh`.

### 2. Disposable Docker Integration Suite (`./tests/run-integration.sh`)

Every integration test runs in an isolated environment using:
- A unique disposable project name (`buzz-ci-...` / `buzz-disp-...`)
- High-port loopback bindings
- Temporary state and backup directories
- Automated cleanup traps registered before any Docker mutations (`docker compose down -v --remove-orphans`)

Gates:
- `fresh_local_test.sh`: Verifies local stack start, readiness health, loopback binding on high port, data persistence across restart, and clean shutdown.
- `backup_restore_test.sh`: Seeds sentinel data across PostgreSQL, Redis (RDB snapshot), MinIO (`mc` API mirror), and Git. Performs quiesced backup, verifies archive protocol v2 preflight barrier, wipes live data, tests invalid archive non-mutation, restores, and validates sentinels post-restore.
- `exposure_public_tls_test.sh`: Exercises public-tls mode with Caddy proxy routing, reconfigures back to local mode, and verifies Caddy container removal and loopback-only binding.
- `upgrade_test.sh`: Verifies pre-upgrade backup creation, failed upgrade target handling, active lock preservation, upgrade journal creation, and refusal of ordinary `up` during indeterminate state.
- `arm64_emulation_test.sh`: Probes `linux/arm64` container execution under QEMU for all locked runtime and utility images and renders full ARM64 Compose topology.

## Execution Commands

```bash
# Run host-safe static test suite
./tests/run-static.sh

# Run complete disposable Docker integration suite
./tests/run-integration.sh

# Run static doctor check
./buzz-deploy doctor --static

# Run full Docker preflight doctor check
./buzz-deploy doctor --docker
```
