# Configuration Guide

`buzz_deploy` provides an interactive onboarding CLI (`./buzz-deploy init`) and static preflight checker (`./buzz-deploy doctor`).

## Exposure Modes

1. **`local` (Default)**:
   - Publishes the relay service strictly on `127.0.0.1:${BUZZ_HTTP_PORT}` (default port 3000).
   - No public TLS or reverse proxy.
   - Ideal for loopback access, SSH tunneling, or custom external reverse proxies.

2. **`public-tls`**:
   - Uses upstream Caddy to publish on host ports 80 and 443.
   - Automatically provisions Let's Encrypt TLS certificates for `${BUZZ_DOMAIN}`.
   - Requires explicit opt-in confirmation during `init`.

## Environment & Secrets (`deploy/compose/.env`)

The generated `.env` file uses mode `0600` and contains:
- `RELAY_OWNER_PUBKEY`: 64-character hex Nostr public key.
- `BUZZ_RELAY_PRIVATE_KEY`: Cryptographically generated 64-hex key.
- `BUZZ_GIT_HOOK_HMAC_SECRET`: Cryptographically generated secret.
- `POSTGRES_PASSWORD`, `REDIS_PASSWORD`, `BUZZ_S3_SECRET_KEY`: High-entropy random passwords.
- `BUZZ_REQUIRE_AUTH_TOKEN=true` and `BUZZ_REQUIRE_RELAY_MEMBERSHIP=true`.

## Static Doctor

Run static verification without Docker:
```bash
./buzz-deploy doctor --static
```
