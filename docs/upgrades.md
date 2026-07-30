# Upgrade Guide

`buzz_deploy` uses pinned OCI image digests and vendored upstream bundle files for deterministic upgrades.

## Checking for Upgrade Changes

```bash
./buzz-deploy upgrade plan
```

`upgrade plan` compares the active deployment state with `deploy/upstream.lock.json` and reports image or bundle changes without modifying runtime state.

## Applying Upgrades

Applying an upgrade requires creating a verified backup:

```bash
./buzz-deploy upgrade apply --backup-dir /absolute/path/to/backups
```

### Upgrade Steps

1. Run preflight safety check and verify active project lock.
2. Execute a mandatory full backup.
3. Pull updated immutable OCI images.
4. Apply Compose changes and start upgraded containers (`up -d --wait`).
5. Update `.buzz-deploy/active-lock.json` upon successful container readiness.
