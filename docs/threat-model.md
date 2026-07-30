# Threat Model

## Assets

- **Relay Identity & Secrets**: Owner Nostr public key, relay private key, Git HMAC secret.
- **Database Credentials**: Postgres password, Redis password, MinIO access/secret keys.
- **Application Data**: Relay messages in Postgres, object media in MinIO, repositories in Git volume, state in Redis.
- **TLS Certificates**: Caddy ACME keys and certificates.
- **Backup Archives**: Full snapshot of configuration, secrets, and data.

## Security Controls

1. **Closed Relay Defaults**: Closed mode is strictly enforced (`BUZZ_REQUIRE_AUTH_TOKEN=true`, `BUZZ_REQUIRE_RELAY_MEMBERSHIP=true`).
2. **Loopback Binds**: Default `local` mode binds relay service ports only to `127.0.0.1`. Database, Redis, and MinIO storage ports are never host-published.
3. **Public Exposure Safeguards**: `public-tls` mode requires explicit operator opt-in and valid FQDN domain input.
4. **Immutable Digests**: Production images must be referenced by OCI sha256 digests.
5. **Restrictive File Modes**: Secret-bearing `.env` and `.buzz-deploy/` files are written atomically with mode `0600`.
6. **No Secret Leaks**: Scripts and test suites must redact secrets from logs and standard output.

## Residual Risks

- Single-host hardware or OS failure.
- Volumetric Denial of Service on public exposure ports (80/443).
- Plaintext secrets and backups stored on operator-controlled host disks (operator must use encrypted disks/backups).
- Non-reversible upstream database migrations.
