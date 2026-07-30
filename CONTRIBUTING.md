# Contributing to Buzz Deploy

Thank you for contributing to `buzz_deploy`! This repository provides an operator-focused deployment wrapper for Block Buzz.

## Baseline & Compatibility

- **Supported OS**: Ubuntu 24.04 LTS / Debian 12+ (`amd64` and `arm64`).
- **Dependencies**: Bash (>= 4.4), `openssl`, standard Unix utilities, Docker Engine (>= 24.0), Docker Compose plugin (>= 2.24.4).
- **Upstream Pin Policy**: Production deployments use immutable OCI image digests and vendored upstream bundle files from `https://github.com/block/buzz`.

## Development & Testing Workflow

### Static Tests (No Docker Required)

All shell scripts, syntax checks, and configuration contract tests can run without Docker:

```bash
./tests/run-static.sh
```

Static checks include:
- `bash -n` syntax validation on all scripts.
- ShellCheck linting (if installed locally).
- Configuration parser and secret generation contracts.
- Deterministic onboarding wizard tests.
- Compose argument and file-ordering contracts.
- Upstream bundle hash integrity checks.

### Integration Tests (Docker Required)

Integration tests validate container health, persistence, backup/restore, and upgrades using disposable Docker Compose projects:

```bash
./tests/run-integration.sh
```

## Upstream Refresh Policy

Vendored upstream files in `deploy/compose/` must never be modified manually. To update the vendored upstream files from a reviewed commit in `https://github.com/block/buzz`:

```bash
./scripts/refresh-upstream.sh --ref <40-character-commit-sha>
```

The refresh tool verifies hashes, updates `deploy/upstream.lock.json`, and outputs a diff for review.

## Code Style & Safety Guidelines

1. **No Silent Changes**: Do not mutate upstream application behavior or override ports without explicit configuration.
2. **Secret Safety**: Secrets must never be logged, printed in error tracebacks, or written to public files.
3. **Atomic File Writes**: Use `umask 077` and atomic write-and-rename for configuration files.
4. **Shell Security**: Quote variables, check exit status, use `set -euo pipefail`.
