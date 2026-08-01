# Upgrade Guide

`buzz_deploy` uses pinned OCI image digests, an exact provenance lock, and
vendored upstream files for deterministic upgrades.

## Inspecting a target

```bash
./buzz-deploy upgrade plan
```

The plan compares immutable active deployment A with target repository lock B
without changing Docker or active state.

## Applying an upgrade

```bash
./buzz-deploy upgrade apply --backup-dir /absolute/path/to/backups
```

The apply sequence is:

1. Validate stable active A and exact target B provenance.
2. Copy A's active lock to a read-only transaction snapshot.
3. Create and verify a full backup using only A's lock and utility images.
4. Write an A-to-B journal containing both deployment IDs and the A archive.
5. Pull and start B, waiting for readiness.
6. Replace the active lock with B only after B is fully ready.

The repository may already contain B when backup begins; that does not change
the backup's A provenance.

## Recovering from a failed target B

If B cannot be pulled or does not become ready, the wrapper starts A using
image overrides generated from the immutable A snapshot. It does not activate
B. The active lock remains A and the journal records `RECOVERED_ACTIVE`.
Ordinary mutating commands remain blocked while that journal exists.

Use the archive path reported by the failed upgrade:

```bash
./buzz-deploy backup verify /absolute/path/to/buzz-backup-<UTC>.tar.gz
./buzz-deploy restore /absolute/path/to/buzz-backup-<UTC>.tar.gz \
  --confirm-project buzz-prod
```

Add `--allow-public-exposure` when recovering an already configured public-TLS
deployment. Restore validates against active A and starts A even if target B is
still checked out. A successful restore clears the recovered-upgrade journal
and restores PostgreSQL, Redis, MinIO, Git, and Caddy stores where applicable.

If the repository still contains B afterward, ordinary mutators continue to
refuse the A/B provenance divergence. Either retry a corrected B through
`upgrade apply`, or reinstall/checkout the wrapper version whose repository
lock exactly matches active A. Do not manually edit the active lock or copy an
unvalidated lock out of the archive.
