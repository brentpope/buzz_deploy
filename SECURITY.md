# Security Policy

## Supported Versions

Only the latest release of `buzz_deploy` on the `main` branch receives security updates.

| Version | Supported          |
| ------- | ------------------ |
| Main    | :white_check_mark: |
| Older   | :x:                |

## Reporting a Vulnerability

### Buzz Deploy (Wrapper Vulnerabilities)

If you discover a security vulnerability in this deployment wrapper (`buzz_deploy`), please report it using GitHub's **Private Vulnerability Reporting**:

1. Navigate to the main page of the repository: `https://github.com/brentpope/buzz_deploy`.
2. Click the **Security** tab.
3. Click **Report a vulnerability** to open the advisory reporting form.

Do **NOT** open public issues for security vulnerabilities.

### Upstream Buzz Application Vulnerabilities

If you discover a security issue in the upstream Block Buzz application (`https://github.com/block/buzz`) or any of its container images:

- Report the issue directly to the upstream maintainers at Block Buzz per their security policy (`https://github.com/block/buzz/security/policy`).
- Do not report upstream application bugs as `buzz_deploy` wrapper vulnerabilities.

## Security Baseline & Architecture

- **Closed Relay Defaults**: Closed mode (`BUZZ_REQUIRE_AUTH_TOKEN=true`, `BUZZ_REQUIRE_RELAY_MEMBERSHIP=true`).
- **Loopback Binding**: Default mode (`local`) binds published relay ports strictly to `127.0.0.1`.
- **Public Exposure**: Public TLS mode requires explicit operator opt-in and domain configuration.
- **Secret Isolation**: Configuration and state files are written with permissions `0600`. Secrets are never logged or committed to Git.
- **Immutable Container Digests**: Production configuration mandates pinned OCI container digests (`sha256:...`).
