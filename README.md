# Buzz Deploy

`buzz_deploy` is a Docker-first, single-host deployment wrapper for [Block Buzz](https://github.com/block/buzz).

## Features & Security Guarantees

- **Production-Only Topology**: Vendors and executes Block Buzz's official single-node production bundle (`deploy/compose`).
- **Closed Relay Defaults**: Enables `BUZZ_REQUIRE_AUTH_TOKEN` and `BUZZ_REQUIRE_RELAY_MEMBERSHIP` out of the box.
- **Loopback-First Binding**: Default exposure mode (`local`) binds published relay ports strictly to `127.0.0.1`.
- **Immutable Container Digests**: Production runs strictly against immutable OCI image digests (`sha256:...`).
- **Zero Host Mutation**: Never alters host firewalls, DNS settings, or package managers.
- **Maintenance-Quiesced Backups**: Captures consistent Postgres, Redis, MinIO, Git, and configuration data in a strict plaintext archive that must be stored encrypted off-host.

## System Requirements

- **Supported OS**: Ubuntu 24.04 LTS / Debian 12+ (`amd64` and `arm64`).
- **Prerequisites**: Bash (>= 4.4), `openssl`, Docker Engine (>= 24.0), Docker Compose plugin (>= 2.24.4).

## Quick Start

No third-party API key is required. Base local Buzz needs no domain, DNS, firewall, or public TLS.

```bash
# Onboard interactively (generates or imports a Nostr owner identity)
./buzz-deploy init

# Run static preflight check
./buzz-deploy doctor --static

# Start the stack (requires Docker)
./buzz-deploy up
```

During `init` you can **Generate a new Nostr owner identity** or import an existing 64-hex public key. A generated owner private scalar is stored only in a local mode-`0600` recovery file and is never copied to the Compose `.env` or printed to standard output.

## Documentation

- [Configuration Guide](docs/configuration.md)
- [Operations Guide](docs/operations.md)
- [Backup & Restore Guide](docs/backup-restore.md)
- [Upgrade Guide](docs/upgrades.md)
- [Threat Model](docs/threat-model.md)
- [Upstream Maintenance](docs/upstream-maintenance.md)
- [Tenant Farm Phase](docs/tenant-farm-phase.md)

## License

`buzz_deploy` is licensed under the [Apache-2.0 License](LICENSE).
