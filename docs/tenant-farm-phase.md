# Tenant Farm Phase (Future Scope)

This document describes the planned **tenant-farm** next phase — **not** the current CLI, which is an operator onboarding wizard for one private/local Buzz test stack.

## Architecture

Each client (tenant) receives a separate private Compose stack or project containing:

- A dedicated relay instance
- A dedicated Postgres database
- A dedicated Redis instance
- A dedicated MinIO instance
- A dedicated Git repository

Application access only: customers never receive Docker or host access.

## What is not yet implemented

- A multi-tenant control plane
- Tenant provisioning or lifecycle management
- Per-tenant billing or metering
- Centralized OIDC or SSO across tenants
- KMS or Vault-based secret distribution
- Backup platform or disaster recovery orchestration across tenants
- Public DNS or TLS automation per tenant

## Security boundary

The threat model for this future phase assumes:

- **Centrally operated platform/host operators are trusted.** They control Docker, SSH, and the host OS.
- **Protection is required against cross-tenant access** and accidental exposure via Git repositories, container images, logs, or backups.
- A trusted Docker operator can inspect a tenant's own internal runtime environment (environment variables, process state, filesystem). Tenants must not store secrets they expect the platform operator cannot read.
- Network isolation is enforced through separate Compose network namespaces per tenant.
- Resource quotas and rate limits will be applied at the Compose/OS level, not in application code.

## Relationship to current `buzz-deploy init`

The current wizard creates a **single** local Buzz stack. The tenant-farm phase will reuse the same per-stack Compose topology but add a management layer to create, start, stop, and destroy per-tenant stacks. Until then, each operator runs their own stack independently.