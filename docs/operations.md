# Operations & Maintenance Guide

This document provides day-to-day operational procedures and a release verification checklist for `buzz_deploy`.

## Command Reference

| Command | Description | Notes |
| ------- | ----------- | ----- |
| `./buzz-deploy init` | Interactive/non-interactive onboarding | Generates mode `0600` `.env` & secrets |
| `./buzz-deploy reconfigure` | Update settings safely | Preserves existing non-secret and secret parameters |
| `./buzz-deploy doctor --static` | Run static preflight checks | Checks lock schema, file hashes, and image digest pins |
| `./buzz-deploy doctor --docker` | Run Docker/Compose preflight checks | Requires Docker Engine 24+ and Compose v2.24.4+ |
| `./buzz-deploy up` | Start the container stack | Runs in background with `--wait` under operation lock |
| `./buzz-deploy down` | Stop the container stack | Preserves persistent volumes under operation lock |
| `./buzz-deploy restart` | Restart stack containers | Performs safe restart under operation lock |
| `./buzz-deploy status` | View container status | Displays `docker compose ps` |
| `./buzz-deploy logs [service]` | View container logs | Supports `--tail N`; output is secret-redacted |
| `./buzz-deploy members add <key>` | Add relay member | Upstream interface (`add-member --pubkey`) with collision guard |
| `./buzz-deploy members remove <key>` | Remove relay member | Upstream interface (`remove-member --pubkey`) |
| `./buzz-deploy members list` | List relay members | Upstream interface (`list-members`) |
| `./buzz-deploy migrate` | Run database migrations | Applies migrations on running relay stack |
| `./buzz-deploy backup create` | Capture consistent backup | Exports Postgres, Redis, MinIO, Git, Caddy state |
| `./buzz-deploy backup verify <tar>` | Check backup archive integrity | Verifies `SHA256SUMS`, manifest & component data stores |
| `./buzz-deploy restore <tar>` | Restore deployment from backup | Whitelists archive members and restores full data stores |
| `./buzz-deploy upgrade plan` | Inspect upgrade diff | Non-mutating comparison |
| `./buzz-deploy upgrade apply` | Execute upgrade with backup | Requires Docker & verified backup before pulling |

## Membership Administration Runbook

To grant relay access to a Nostr public key:

```bash
# Add a member (64-character hex or valid npub)
./buzz-deploy members add npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq --role member

# Add an admin
./buzz-deploy members add 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef --role admin

# List current members
./buzz-deploy members list

# Remove a member
./buzz-deploy members remove npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
```

## Manual Clean-Host Release Validation Checklist

Before releasing a new version of `buzz_deploy`, test on clean Ubuntu 24.04 LTS (`amd64` and `arm64`) hosts:

- [ ] **Fresh Onboarding**:
  - Run `./buzz-deploy init --non-interactive --mode local --owner-pubkey <64-hex>`.
  - Assert `.env` permissions are `0600` and `BUZZ_AUTO_MIGRATE=true`.
- [ ] **Static Doctor**:
  - Run `./buzz-deploy doctor --static`. All static checks pass.
- [ ] **Stack Startup & Health**:
  - Run `./buzz-deploy up`.
  - Assert `relay`, `postgres`, `redis`, `minio`, `minio-init` containers become healthy.
- [ ] **Loopback Binding Verification**:
  - Run `ss -tulpn | grep 3000`. Assert relay binds strictly to `127.0.0.1:3000`.
  - Assert no database or storage ports (5432, 6379, 9000, 9001) are exposed to the host.
- [ ] **Backup & Restore Drill**:
  - Execute `./buzz-deploy backup create --output /tmp/backups`.
  - Verify archive integrity with `./buzz-deploy backup verify <archive>`.
  - Execute `./buzz-deploy restore <archive> --confirm-project buzz-prod`.
  - Confirm Postgres database, Redis dataset, MinIO media, Git repositories, and Caddy state are restored.
- [ ] **Public TLS Verification (Optionally on public host)**:
  - Run `./buzz-deploy reconfigure --mode public-tls --domain <test-fqdn> --accept-public-exposure`.
  - Confirm Caddy obtains valid TLS certificates and routes WebSocket traffic.
