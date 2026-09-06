# Buzz Deploy

`buzz_deploy` is a Docker-first, single-host deployment wrapper for [Block Buzz](https://github.com/block/buzz).

## Features & Security Guarantees

- **Production-Only Topology**: Vendors and executes Block Buzz's official single-node production bundle (`deploy/compose`).
- **Closed Relay Defaults**: Enables `BUZZ_REQUIRE_AUTH_TOKEN` and `BUZZ_REQUIRE_RELAY_MEMBERSHIP` out of the box.
- **Loopback-First Binding**: Default exposure mode (`local`) binds published relay ports strictly to `127.0.0.1`.
- **Immutable Container Digests**: Production runs strictly against immutable OCI image digests (`sha256:...`).
- **Zero Host Mutation**: Never alters host firewalls, DNS settings, or package managers.
- **Maintenance-Quiesced Backups**: Captures atomic backups of Postgres, Redis, MinIO, Git data, and configuration.

## System Requirements

- **Supported OS**: Ubuntu 24.04 LTS / Debian 12+ (`amd64` and `arm64`).
- **Prerequisites**: Bash (>= 4.4), Python 3.10+, `openssl`, Docker Engine (>= 24.0), Docker Compose plugin (>= 2.24.4).

## Quick Start

```bash
# Onboard interactively
./buzz-deploy setup

# Run static preflight check
./buzz-deploy doctor --static

# Start the stack (requires Docker)
./buzz-deploy up
```

## Documentation

- [Configuration Guide](docs/configuration.md)
- [Operations Guide](docs/operations.md)
- [Backup & Restore Guide](docs/backup-restore.md)
- [Upgrade Guide](docs/upgrades.md)
- [Threat Model](docs/threat-model.md)
- [Upstream Maintenance](docs/upstream-maintenance.md)

## License

`buzz_deploy` is licensed under the [Apache-2.0 License](LICENSE).

The guided setup saves nonsecret progress, supports back/quit/resume, shows a final review, delegates to native init/reconfigure and doctor, and starts containers only after explicit consent. `setup --status` reports configuration readiness; it does not replace live health or an owner-client connection test. See docs/onboarding.md.
