# Operations & Maintenance Guide

## Command reference

| Command | Purpose | Safety boundary |
| --- | --- | --- |
| `./buzz-deploy init` | Create mode `0600` configuration and secrets; generate or import Nostr owner identity | Public TLS requires `--accept-public-exposure` |
| `./buzz-deploy reconfigure` | Change local configuration | Requires stable active state; public to local requires `--confirm-local-transition` |
| `./buzz-deploy doctor --static` | Validate host-side contracts | No Docker mutation |
| `./buzz-deploy doctor --docker` | Validate Docker/Compose and locked images | Read-only probes plus disposable utility runs |
| `./buzz-deploy up` | Start and wait for health | First start refuses existing/unqueryable project resources; later starts require stable active state |
| `./buzz-deploy down` | Stop containers, preserve volumes | Requires stable active state |
| `./buzz-deploy restart` | Reconcile and recreate containers | Requires stable active state and readiness |
| `./buzz-deploy status` | Show Compose status | Read-only |
| `./buzz-deploy logs [service]` | Show redacted logs | Read-only; supports `--tail N` |
| `./buzz-deploy members add/remove` | Change relay membership | Requires stable active state and readiness |
| `./buzz-deploy members list` | List relay membership | Read-only |
| `./buzz-deploy migrate` | Run database migrations | Requires stable active state and readiness |
| `./buzz-deploy backup create` | Export all configured persistent stores | Requires healthy immutable active provenance |
| `./buzz-deploy backup verify <tar>` | Validate archive v2 against active provenance | Does not encrypt or authenticate authorship |
| `./buzz-deploy restore <tar>` | Destructively recover all stores | Complete local plan and archive preflight precede mutation |
| `./buzz-deploy upgrade plan` | Compare active A with target B | Non-mutating |
| `./buzz-deploy upgrade apply` | Back up A, then attempt B | Activates B only after readiness; restarts A on B failure |

## Stable active deployment guard

Every mutating operation is serialized by the installation-local operation
lock. The central guard validates exact active-lock schema, repository
provenance where required, project-bound protected state, configuration, absent
incomplete restore/upgrade journals, and required service readiness. Missing,
corrupt, divergent, or ambiguous state is refused with exit status 4.

Production always uses project `buzz-prod` and state beneath its installation
root. Ambient `BUZZ_TEST_MODE`, `BUZZ_PROJECT_NAME`, `REPO_ROOT`, or `STATE_DIR`
values cannot redirect a production command.

## Common procedures

Entering public-TLS mode requires explicit exposure consent:

```bash
./buzz-deploy reconfigure --mode public-tls \
  --domain buzz.example.com \
  --accept-public-exposure
```

Leaving public-TLS mode removes Caddy and changes bindings, so it also requires
explicit transition consent:

```bash
./buzz-deploy reconfigure --mode local --confirm-local-transition
./buzz-deploy restart
```

Create, verify, and restore a local-mode backup with:

```bash
./buzz-deploy backup create --output /absolute/encrypted-off-host-path
./buzz-deploy backup verify /path/to/buzz-backup-<UTC>.tar.gz
./buzz-deploy restore /path/to/buzz-backup-<UTC>.tar.gz \
  --confirm-project buzz-prod
```

For a public-TLS restore, append `--allow-public-exposure`. See the backup and
upgrade guides for archive limitations and failed-B recovery.

## Verification checklist

- Run `./tests/run-static.sh`; note honestly whether ShellCheck was available.
- Run every real integration script individually.
- Run `./tests/run-integration.sh` as the aggregate gate.
- Confirm relay is loopback-only in local mode and no store ports are exposed.
- Confirm there are no residual `buzz-disp-*`/`buzz-ci-*` resources by exact
  Compose project labels.
- Confirm the arm64 gate used its dedicated daemon and shared image IDs are
  unchanged.
- Review the full branch diff and run `git diff --check` against the approved
  baseline.

Successful checks are not a release decision. Security/recovery and test-truth
reviews must still be completed before any release approval.
