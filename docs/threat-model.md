# Threat Model

## Assets

- **Relay Identity & Secrets**: Owner Nostr public key (**recovery-critical private scalar stored only in local mode-`0600` file**), relay private key, Git HMAC secret.
- **Database Credentials**: Postgres password, Redis password, MinIO access/secret keys.
- **Application Data**: Relay messages in Postgres, object media in MinIO, repositories in Git volume, state in Redis.
- **TLS Certificates**: Caddy ACME keys and certificates.
- **Backup Archives**: Full snapshot of configuration, secrets, and data.

## Trust Boundary

This deployment model assumes a **centrally operated platform** where host operators are trusted. The protections below guard against:

- **Cross-tenant access** (relevant for the future tenant-farm phase — currently each operator runs one stack).
- **Accidental exposure** of secrets through Git repositories, container images, logs, or backup archives.

A trusted Docker operator can inspect any tenant's internal runtime environment (environment variables, process state, filesystem). This is an accepted property of the deployment model — the security design prevents accidental leakage and cross-tenant reach, but does not prevent a host operator from reading what they have direct access to.

## Security Controls

1. **Closed Relay Defaults**: Closed mode is strictly enforced (`BUZZ_REQUIRE_AUTH_TOKEN=true`, `BUZZ_REQUIRE_RELAY_MEMBERSHIP=true`).
2. **Loopback Binds**: Default `local` mode binds relay service ports only to `127.0.0.1`. Database, Redis, and MinIO storage ports are never host-published.
3. **Public Exposure Safeguards**: `public-tls` mode requires explicit operator opt-in and valid FQDN domain input.
4. **Immutable Digests**: Production images must be referenced by OCI sha256 digests.
5. **Restrictive File Modes**: Secret-bearing `.env` and `.buzz-deploy/` files are written atomically with mode `0600`.
6. **No Secret Leaks**: Scripts and test suites must redact secrets from logs and standard output.
7. **Recovery-Key and Backup Boundary**: The generated owner recovery key is excluded from backup payloads. Backup archives intentionally contain runtime configuration, service credentials, and data; they are plaintext and must be encrypted before off-host storage.

## Residual Risks

- Single-host hardware or OS failure.
- Volumetric Denial of Service on public exposure ports (80/443).
- Plaintext secrets and backups stored on operator-controlled host disks (operator must use encrypted disks/backups).
- Non-reversible upstream database migrations.
- A host operator with Docker access can read environment variables and filesystem contents of any container, including secrets. This is inherent to the deployment model and not prevented by this wrapper.
