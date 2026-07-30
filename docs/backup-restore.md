# Backup & Restore Guide

## Backup Creation

`buzz_deploy` creates consistent, maintenance-quiesced backups:

```bash
./buzz-deploy backup create --output /absolute/path/to/backups
```

### Backup Contents

- `manifest.json`: Format version, UTC timestamps, upstream lock details, exposure mode.
- `deploy/compose/.env`: Configuration and secrets (mode `0600`).
- Postgres database dump (`postgres.dump`).
- Redis state snapshot (`dump.rdb`).
- MinIO media bucket mirror.
- Git data volume archive.
- `SHA256SUMS`: Hash manifest covering all archive components.

### Security Requirement

Backups contain plaintext secrets and database contents. Operators **must** store backup archives in operator-managed encrypted off-host locations.

## Backup Verification

```bash
./buzz-deploy backup verify /path/to/buzz-backup-<UTC>.tar.gz
```

## Restore Workflow

Restoring is a guarded, destructive action:

```bash
./buzz-deploy restore /path/to/buzz-backup-<UTC>.tar.gz --confirm-project buzz-prod
```
