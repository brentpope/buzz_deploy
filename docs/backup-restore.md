# Backup & Restore Guide

## Creating a backup

```bash
./buzz-deploy backup create --output /absolute/path/to/backups
```

Backup creation requires a healthy, stable active deployment whose immutable
active lock matches the checked-out repository lock. The relay (and Caddy in
public-TLS mode) is quiesced while the stores are exported. The archive is
verified before it is published and is written with mode `0600`.

During an upgrade, the wrapper snapshots immutable active deployment A before
consulting target B. The mandatory pre-upgrade backup, its utility images, its
manifest provenance, and its deployment ID are all derived from that A
snapshot.

## Archive protocol v2

Every archive has this exact base layout:

```text
manifest.json
metadata/source-lock.json
metadata/minio-inventory.json
metadata/git-inventory.json
payload/config.env
payload/postgresql.dump
payload/redis.rdb
payload/minio.objects.tar
payload/git.volume.tar
```

Public-TLS archives additionally contain:

```text
metadata/caddy-data-inventory.json
metadata/caddy-config-inventory.json
payload/caddy-data.volume.tar
payload/caddy-config.volume.tar
```

`manifest.json` uses protocol `buzz-deploy-backup/v2`. It records the exact
source lock hash/deployment ID, image and utility digest maps, exposure mode,
store schemas, and a media type, typed byte size, and SHA-256 for every other
component. There is no `SHA256SUMS` member.

## Security properties and limits

The archive is plaintext. In particular, `payload/config.env` contains the
deployment secrets. Component SHA-256 checks and exact matching against the
locally trusted active lock detect corruption and incompatible provenance, but
the archive is neither encrypted nor independently authenticated with a
signature or MAC.

Store archives only in an operator-managed encrypted off-host destination.
Protect both the archive and the active lock used to authenticate its expected
provenance. Do not publish an archive or attach it to an issue or build log.

One-off MinIO utilities receive credentials through transaction-scoped `0400`
read-only files. Secret values are not placed in utility command arguments,
Docker environment metadata, or normal command output. The defined plaintext
archive payload remains the intentional exception.

## Verifying a backup

```bash
./buzz-deploy backup verify /path/to/buzz-backup-<UTC>.tar.gz
```

Verification requires the local configuration and a trusted active lock. It
checks exact archive membership and schema, path safety, component hashes and
sizes, store inventories and formats, configuration semantics, exposure mode,
project identity, image/utility provenance, and the active deployment ID. A
successful verification does not encrypt the archive or prove who created it.

## Restoring

Restore is destructive and requires a healthy stable active deployment plus an
exact project confirmation:

```bash
./buzz-deploy restore /path/to/buzz-backup-<UTC>.tar.gz \
  --confirm-project buzz-prod
```

For an already configured public-TLS deployment, operation-local consent is
also mandatory:

```bash
./buzz-deploy restore /path/to/buzz-backup-<UTC>.tar.gz \
  --confirm-project buzz-prod \
  --allow-public-exposure
```

Before any container stop, volume removal, or state mutation, the wrapper
builds a local restore plan from the current configuration, protected state,
active lock, fixed project identity, and explicit public-exposure consent. It
then validates the archive and renders its staged configuration with Compose.
Archive mode/configuration is compatibility evidence only: it never selects
the destructive project, volumes, exposure mode, or installed configuration.
A mode mismatch is refused rather than converted during restore.

After the preflight barrier, the transaction journal progresses through
pre-mutation, mutation, recovery validation, and complete states. A failure
after mutation starts leaves a recovery-required journal; ordinary mutating
commands refuse until the recovery is explicitly completed.
