# Upstream Maintenance Guide

This document describes how maintainers review, vendor, and update upstream Block Buzz release bundles in `buzz_deploy`.

## Upstream Release Verification Process

1. **Verify Upstream Commit & Image**:
   - Upstream repo: `https://github.com/block/buzz`
   - Ensure the upstream commit contains valid `deploy/compose/` bundle files.
   - Confirm multi-architecture OCI images (`linux/amd64`, `linux/arm64`) are published at `ghcr.io/block/buzz@sha256:...`.

2. **Execute Upstream Refresh Script**:
   ```bash
   ./scripts/refresh-upstream.sh --ref <40-character-commit-sha>
   ```

3. **Audit Upstream Diff**:
   - Check for changes in environment variable names or default ports.
   - Verify that upstream `compose.yml` base retains health checks, volume definitions, and service names.
   - Check if database migrations or schema adjustments are required.

4. **Run Static & Contract Tests**:
   ```bash
   ./tests/run-static.sh
   ```

5. **Commit the Reviewed Pin**:
   - Create a conventional commit updating `deploy/upstream.lock.json` and `deploy/compose/`.
