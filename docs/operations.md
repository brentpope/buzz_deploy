# Operations & Maintenance Guide

This document provides day-to-day operational procedures and a release verification checklist for `buzz_deploy`.

## Command Reference

| Command | Description | Notes |
| ------- | ----------- | ----- |
| `./buzz-deploy init` | Interactive/non-interactive onboarding | Generates mode `0600` `.env` & secrets |
| `./buzz-deploy reconfigure` | Update settings safely | Preserves existing stable secrets |
| `./buzz-deploy doctor --static` | Run static preflight checks | No Docker required |
| `./buzz-deploy doctor --docker` | Run Docker/Compose preflight checks | Requires Docker Compose v2.24.4+ |
| `./buzz-deploy up` | Start the container stack | Runs in background with `--wait` |
| `./buzz-deploy down` | Stop the container stack | Preserves persistent volumes |
| `./buzz-deploy restart` | Restart stack containers | Performs safe restart |
| `./buzz-deploy status` | View container status | Displays `docker compose ps` |
| `./buzz-deploy logs [service]` | View container logs | Supports `--tail N` |
| `./buzz-deploy members add <key>` | Add relay member | Serial execution via `buzz-admin` |
| `./buzz-deploy members remove <key>` | Remove relay member | Serial execution |
| `./buzz-deploy members list` | List relay members | Queries relay state |
| `./buzz-deploy backup create` | Capture consistent backup | Maintenance quiesced |
| `./buzz-deploy backup verify <tar>` | Check backup archive integrity | Verifies `SHA256SUMS` & manifest |
| `./buzz-deploy restore <tar>` | Restore deployment from backup | Requires `--confirm-project buzz-prod` |
| `./buzz-deploy upgrade plan` | Inspect upgrade diff | Non-mutating comparison |
| `./buzz-deploy upgrade apply` | Execute upgrade with backup | Requires `--backup-dir /path` |

## Membership Administration Runbook

To grant relay access to a Nostr public key:

```bash
# Add a member (64-character hex or npub)
./buzz-deploy members add npub10123456789abcdef0123456789abcdef0123456789abcdef0123456789 --role member

# Add an admin
./buzz-deploy members add 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef --role admin

# List current members
./buzz-deploy members list

# Remove a member
./buzz-deploy members remove npub10123456789abcdef0123456789abcdef0123456789abcdef0123456789
```

## Manual Clean-Host Release Validation Checklist

Before releasing a new version of `buzz_deploy`, test on clean Ubuntu 24.04 LTS (`amd64` and `arm64`) hosts:

- [ ] **Fresh Onboarding**:
  - Run `./buzz-deploy init --non-interactive --mode local --owner-pubkey <64-hex>`.
  - Assert `.env` permissions are `0600`.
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
  - Run `./buzz-deploy up` and confirm relay liveness.
- [ ] **Public TLS Verification (Optionally on public host)**:
  - Run `./buzz-deploy reconfigure --mode public-tls --domain <test-fqdn> --accept-public-exposure`.
  - Confirm Caddy obtains valid TLS certificates and routes WebSocket traffic.
