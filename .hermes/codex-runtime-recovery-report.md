# Codex Runtime Recovery Report

**Date:** 2026-08-01

**Branch:** `fix/runtime-redesign`

**Implementation commit:** `101e58eaba97c853637521daa6b8f6eb753f4324`

**Status:** Recovery correction gates passed. Independent final review is still required.

## Recovered implementation

- Replaced the stale local exposure contract with Compose `!override` semantics. A direct render proved `!reset` removes the relay port entirely; the integration gate now validates exactly one `127.0.0.1:<committed-port>:3000` mapping after public-to-local reconfiguration.
- Removed the arm64 render gate's source-root `.env` dependency by using its temporary interpolation env with `docker compose config --no-env-resolution`. Because `config` creates no resources, the erroneous cleanup `down` command was removed.
- Corrected both invalid Bash substring expressions in Docker doctor and proved that the filesystem and MinIO probes are reached in a real disposable Docker scenario.
- Hardened MinIO utility execution with a fixed shell interface, digest-pinned image, explicit platform and project network, read-only root filesystem, no-new-privileges, all capabilities dropped, host UID/GID, and a narrow `noexec,nosuid,nodev` MC config tmpfs.
- Restored Redis 7 snapshots as a least-privilege multipart-AOF base as well as `dump.rdb`, preserving data when append-only mode is enabled.
- Narrowed backup recovery to restart only ingress services that backup stopped. This prevents a pre-upgrade backup from reconciling the active deployment to the target lock before the upgrade journal is written.
- Centralized integration cleanup around exact `com.docker.compose.project` labels. Cleanup errors propagate, and each scenario proves zero labeled containers, volumes, and networks remain.
- Vendored files under `deploy/compose/` were not modified. Static lock/hash contracts verified byte identity, and runtime/helper images remain digest pinned.

## Required command evidence

All commands ran from `/home/brent/buzz_deploy`.

| Command | Result |
|---|---|
| `bash tests/integration/arm64_emulation_test.sh` | Exit 0; all locked arm64 images executed, topology rendered without source `.env`, zero exact-label residuals. |
| `bash tests/integration/fresh_local_test.sh` | Exit 0; real doctor reached both utility probes, local stack and persistence passed, zero exact-label residuals. |
| `bash tests/integration/backup_restore_test.sh` | Exit 0; invalid archive caused no mutation; PostgreSQL, Redis, MinIO, and Git sentinels survived destructive restore; zero exact-label residuals. |
| `bash tests/integration/exposure_public_tls_test.sh` | Exit 0; explicit-consent test Caddy route passed, reconfiguration removed Caddy, committed local port rendered loopback-only and passed readiness, zero exact-label residuals. |
| `bash tests/integration/upgrade_test.sh` | Exit 0; real pre-upgrade backup and verification completed, invalid target pull failed after journal creation, active lock stayed unchanged, ordinary `up` was refused, zero exact-label residuals. |
| `./tests/run-static.sh` | Exit 0; all contract/unit/static doctor checks passed. ShellCheck was not installed and the runner emitted its standard notice. |
| `./tests/run-integration.sh` | Exit 0; all five real Docker scenarios passed and the suite-wide project-label residual check passed. |
| `git diff --check f4d042b..HEAD` | Exit 0 before implementation commit and again at implementation commit `101e58e`; no output. |
| `git diff --check` | Exit 0 before implementation commit; no output. |
| `git diff --cached --check` | Exit 0 immediately before implementation commit; no output. |

The explicit final residual-resource query inspected the Compose project label on every Docker resource and selected projects matching `^buzz-(disp|ci)-`:

```text
containers=<none>
volumes=<none>
networks=<none>
PASS: zero disposable Docker resources
```

## Forensic notes

The preserved timeout patch was not committed wholesale. Unsafe or misleading hunks were replaced, including suppressed cleanup failures, unscoped volume deletion, temporary creation of `deploy/compose/.env`, command-array rewriting in the MinIO runner, and world-writable Redis restore permissions.

Two additional runtime defects were proven during recovery and fixed before the final successful gates:

1. Redis reported healthy but restored no sentinel when only `dump.rdb` was installed under append-only mode.
2. Pre-upgrade backup recovery used `compose up` against target lock B, causing target reconciliation before the upgrade journal existed.

No `buzz-prod` project was started, no public DNS or firewall state was changed, and nothing was pushed or published.
