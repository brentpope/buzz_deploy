# Recovery Safety v2 Implementation Evidence

This is a chronological, append-only account of the approved v2 safety work.
Commands are run from `/home/brent/buzz_deploy` unless stated otherwise. A red
result is retained even when the corresponding behavior is later green.

## Phase 0: baseline and isolated-daemon feasibility

### Baseline

- Starting HEAD: `edad50a4cb2593e46c7288f203f907e9bfcc0089`
- Original review SHA-256:
  `073d7d454e0930ad1acb0c15c87089bb8c0e3ff0390ee9f7c7c3f03ce72302b0`
- Initial containers: none.
- Initial non-default Docker resources: four pre-existing volumes labeled for
  Compose project `buzz-test-debug`; no `buzz-prod` resources.
- Full baseline inventory: `.hermes/rca/release-blockers-v2-baseline.md`.

### Throwaway isolated Docker daemon spike

Rootless attempt used a unique `mktemp` root, a dedicated Unix socket, separate
data and exec roots, `vfs`, `--bridge=none`, and disabled iptables. It failed
before daemon startup with exit 1:

```text
[rootlesskit:parent] error: failed to setup UID/GID map: newuidmap ...
failed: : exec: "newuidmap": executable file not found in $PATH
```

No rootless daemon process remained. The first forensic cleanup check itself
failed because `pgrep -af` matched its own checking command; because cleanup
errors are not suppressed, the temporary directory was left intact. A corrected
process-name-scoped check found no `dockerd` or `rootlesskit` process, after
which deletion of that exact temporary root succeeded.

The isolated data-root alternative then started a rootful daemon via
passwordless `sudo`, using:

```text
socket=/tmp/buzz-isolated-dockerd-spike.l7KuBX/docker.sock
data-root=/tmp/buzz-isolated-dockerd-spike.l7KuBX/data
exec-root=/tmp/buzz-isolated-dockerd-spike.l7KuBX/exec
storage-driver=vfs
bridge=none
iptables=false
ip6tables=false
```

The daemon reported:

```text
isolated-root=/tmp/buzz-isolated-dockerd-spike.l7KuBX/data driver=vfs containers=0 images=0
```

It pulled and successfully ran `hello-world:latest` as a `--rm` container with
`--network none` and labels `com.buzz.test.disposable=true` and
`com.buzz.test.run=recovery-safety-v2-daemon-spike`. A sorted shared-daemon image
ID snapshot compared equal before and after:

```text
shared-image-cache=unchanged
```

The isolated daemon handled SIGINT cleanly (`Daemon shutdown complete`). Exact
process/socket absence checks passed before deleting its unique data root. The
post-cleanup shared-daemon query again showed no containers or Compose networks,
and only the four pre-existing `buzz-test-debug` volumes.

Conclusion: tests must not silently use manifest-only validation. This host can
run the arm64 proof in a rootful, throwaway Docker daemon with an isolated
socket/data/exec root and must fail explicitly when that prerequisite is absent.

## Red/green test ledger

Focused red and corresponding green runs will be appended here before each
phase commit.

### Restore/archive strict-schema red

Command:

```text
bash tests/unit/archive_protocol_test.sh
```

Result: exit 1, as intended against the baseline implementation.

```text
=== Running archive protocol unit tests ===
CREATE_SUCCESS
OK: Valid archive validation passed.
FAIL: Unsupported archive/local-plan mode was accepted
```

The failure proves an archive-controlled unsupported mode was accepted when the
caller echoed that mode back as its expected value. Later cases in the same
focused test also require mandatory component size/digest metadata and exact
utility provenance membership.

### Restore/archive strict-schema green

Command: `bash tests/unit/archive_protocol_test.sh`

Result: exit 0.

```text
OK: Valid archive validation passed.
OK: Unsupported mode rejected.
OK: Missing component size rejected.
OK: Extra utility provenance rejected.
OK: Path traversal attack rejected.
OK: Checksum mismatch rejected.
PASS: Archive protocol unit tests passed.
```

### Local RestorePlan red

Command: `bash tests/unit/restore_plan_test.sh`

Result: exit 2, as intended. The initialized local configuration succeeded,
then the focused test failed because the baseline has no local RestorePlan
implementation:

```text
python3: can't open file '.../lib/buzz-deploy/restore_plan.py': [Errno 2] No such file or directory
```

### Local RestorePlan green

Command: `bash tests/unit/restore_plan_test.sh`

Result: exit 0. The test proved a local plan contains only local project/mode,
the exact four local volume targets, lock/config hashes, no named secret fields,
rejects unsupported mode, rejects public mode without per-operation consent,
and accepts public mode only when durable and per-operation consent both exist.

```text
PASS: Local restore plan unit tests passed.
```

### Restore Compose/consent non-mutation red

Command: `bash tests/unit/restore_preflight_test.sh`

Result: exit 1 with three intended safety assertion failures. The invalid
Compose render restore exited 0 instead of 4 and logged `compose down`, four
`volume rm` calls, restore utility containers, and subsequent `compose up`
calls. The locally unconsented public archive exited 4 only after logging
`compose down` and removal of all six local/public volumes. Ephemeral generated
credential values present in the baseline Docker argument capture are omitted
from this evidence file.

```text
FAIL: Restore with invalid Compose render exited 0, expected 4
FAIL: Restore mutated Docker before rejecting invalid Compose render
FAIL: Public archive selected destructive Docker targets before local consent
FAIL: 3 restore preflight safety assertions failed
```

### Restore Compose/consent non-mutation green

Command: `bash tests/unit/restore_preflight_test.sh`

Result: exit 0. Both failures were rejected with an empty Docker mutation log.

```text
PASS: Restore preflight rejects unsafe plans with zero Docker mutation.
```

Compatibility command: `bash tests/unit/restore_test.sh`

Result: exit 0, including valid archive creation, verification, and the normal
mocked restore path.

Phase-focused regression commands after adding explicit transaction states:

```text
bash tests/unit/archive_protocol_test.sh
bash tests/unit/restore_plan_test.sh
bash tests/unit/restore_preflight_test.sh
bash tests/unit/restore_test.sh
bash tests/unit/backup_test.sh
```

Result: all exited 0. The restore transaction now records `PRE_MUTATION`,
`MUTATION`, `RECOVERY`, and `COMPLETE`; incomplete post-barrier exits preserve a
`RECOVERY_REQUIRED` journal and staging data.

### Active-A backup/failed-B recovery red

Command: `bash tests/unit/upgrade_test.sh`

Result: exit 1 after the forced B readiness failure. The pre-upgrade archive
contained the mutable repository B lock hash instead of immutable active A:

```text
FAIL: Failed B archive must be bound to active A
Expected: c5ca8decf011533c5db2ea0839ca225f3878f7717966dfee405be22082f91d92
Actual:   16546f8fbe60615b4e5cd523ba1b3db54bf3d85517b0729e41edc23f96c8a287
```

Command: `bash tests/unit/backup_test.sh`

Result: exit 1. A generic backup of an initialized but never-activated
installation exited 0 when the new safety contract requires exit 4:

```text
FAIL: ... backup create ... exited with status 0, expected 4
```

### Active-A backup/failed-B recovery green

Commands:

```text
bash tests/unit/backup_test.sh
bash tests/unit/upgrade_test.sh
```

Result: both exited 0. Generic backup refused the missing active lock; after
activation it created and verified an archive. The forced B readiness failure
created an archive whose embedded lock hash exactly matched snapshotted A,
restarted A, recorded `RECOVERED_ACTIVE`, restored the A archive while B
remained checked out, and left `active-lock.json` byte-identical to A.

Compatibility commands:

```text
bash tests/unit/restore_preflight_test.sh
bash tests/unit/restore_test.sh
bash tests/unit/archive_protocol_test.sh
```

Result: all exited 0.

### Utility credential metadata red

Command: `bash tests/unit/utility_runner_test.sh`

Result: exit 1. The generated fixture secret appeared verbatim in the captured
`docker run ... -c` command metadata. The ephemeral value is deliberately not
copied into this evidence file.

```text
FAIL: MinIO secret leaked into Docker command metadata
```

### Utility credential metadata green

Command: `bash tests/unit/utility_runner_test.sh`

Result: exit 0. Captured Docker args contain only the fixed entrypoint path and
`minio-backup` operation token. They do not contain the fixture secret. The
credential mount was read-only, its host file was observed as mode 0400 during
the call, and the transaction credential file was absent afterward.

Phase-focused compatibility commands:

```text
bash tests/contracts/lock_test.sh
bash tests/unit/archive_protocol_test.sh
bash tests/unit/backup_test.sh
bash tests/unit/restore_test.sh
bash tests/unit/upgrade_test.sh
```

Result: all exited 0 with the expanded exact utility capability schema and
fixed filesystem/MinIO operations.

### Central stable-deployment guard red

Command: `bash tests/unit/lifecycle_test.sh`

Result: exit 1 at the first missing-lock table entry:

```text
FAIL: ... ./buzz-deploy restart ... exited with status 0, expected 4
```

The complete table also covers migrate and member add/remove under missing,
divergent/corrupt, restore-journal, and upgrade-journal states, followed by a
healthy-state reachability check.

### Central stable-deployment guard green

Command: `bash tests/unit/lifecycle_test.sh`

Result: exit 0. Restart, migrate, member add, and member remove were all refused
with an empty Docker mutation log for every unsafe state. Each command reached
its mocked Docker operation in healthy state.

```text
PASS: Lifecycle unit tests passed.
```

Guard compatibility run (all exit 0):

```text
bash tests/unit/init_test.sh
bash tests/unit/restore_plan_test.sh
bash tests/unit/backup_test.sh
bash tests/unit/restore_preflight_test.sh
bash tests/unit/restore_test.sh
bash tests/unit/upgrade_test.sh
bash tests/unit/members_test.sh
bash tests/unit/lifecycle_test.sh
```

The protected state schema is now v2 and binds the fixed Docker project name to
the mode/consent record used by the central guard.

### Production test-routing isolation red

Command: `bash tests/unit/cli_test.sh`

Result: exit 1. With `BUZZ_TEST_MODE=1` and a hostile disposable project value,
the production CLI emitted:

```text
docker compose -p buzz-disp-hostile ... up -d --wait
FAIL: Production CLI must retain fixed project identity
```

The subsequent table entry also requires ambient `REPO_ROOT` and `STATE_DIR` to
be ignored by the production dispatcher.

### Copied-root test launcher red

Command: `bash tests/unit/test_launcher_test.sh`

Result: exit 1 because the baseline had no separate test launcher:

```text
tests/integration/test_launcher.sh: No such file or directory
```

### arm64 shared-daemon isolation red

Command: `bash tests/contracts/arm64_isolation_test.sh`

Result: exit 1 without running Docker. The static contract found the exact
shared-cache mutation in the baseline arm64 gate:

```text
88: subprocess.run(["docker", "image", "rm", "-f", rt], capture_output=True)
FAIL: arm64 gate contains shared-daemon image removal
```

### Production/test routing isolation green

Commands:

```text
bash tests/unit/cli_test.sh
bash tests/unit/test_launcher_test.sh
```

Result: both exited 0. Production ignored hostile root/state/test/project
variables and retained `buzz-prod`. The launcher copied the installation,
generated `buzz-disp-launcher-unit` inside that copy, stored state/config under
the copy, and ignored hostile `BUZZ_PROJECT_NAME=buzz-prod`.

### arm64 isolated-daemon green

Commands:

```text
bash tests/contracts/arm64_isolation_test.sh
bash tests/integration/arm64_emulation_test.sh
```

Result: both exited 0. The runtime gate started a dedicated daemon at a unique
`/tmp/buzz-isolated-dockerd.*` socket/data/exec root using `vfs`, executed relay,
PostgreSQL, Redis, MinIO, MinIO client/init, Caddy, and filesystem images as
arm64 under registered QEMU, rendered the arm64 topology, and reported:

```text
OK: All locked runtime & utility images executed under arm64 QEMU successfully.
[ISOLATION] Shared Docker image IDs are unchanged.
PASS: QEMU arm64 container execution probes and topology render verified ...
```

Post-run forensic queries found no isolated data-root directory, no matching
daemon process, no shared-daemon containers or Compose networks, and only the
four pre-existing `buzz-test-debug` volumes.

### Public-to-local consent red

Command: `bash tests/unit/init_test.sh`

Result: exit 1 because a running public-TLS deployment reconfigured to local
mode without a transition confirmation and returned success instead of 4.

```text
FAIL: ... reconfigure ... --mode local ... exited with status 0, expected 4
```

### Public-to-local consent green

Command: `bash tests/unit/init_test.sh`

Result: exit 0. Reconfiguration from a running public-TLS deployment to local
mode returned 4 without `--confirm-local-transition`, then succeeded with the
explicit flag.

### Static regression red after transition policy

Command: `./tests/run-static.sh`

Result: exit 4. The existing restore-preflight fixture performed its intentional
public-to-local setup transition without the newly required consent flag:

```text
[ERROR] Public-to-local reconfiguration requires --confirm-local-transition.
```

### Restore-preflight fixture transition green

Command: `bash tests/unit/restore_preflight_test.sh`

Result: exit 0 after adding explicit consent to that test-only topology
transition. The unsafe archive cases still completed with zero Docker mutation.

### Full static gate green

Command: `./tests/run-static.sh`

Result: exit 0. Bash syntax, contract tests, every unit script, and static doctor
passed. The runner reported that ShellCheck is not installed locally, so no
ShellCheck result is claimed.

### Fresh local integration green

Command: `bash tests/integration/fresh_local_test.sh`

Result: exit 0. The copied-root disposable deployment passed Docker doctor,
loopback binding, persistent-volume restart, and exact-label zero-leak cleanup.

### MinIO credential entrypoint portability red

Command: `bash tests/integration/backup_restore_test.sh`

Result: exit 127 while seeding the MinIO sentinel. The pinned client image does
not contain `sed`, which the new fixed entrypoint had incorrectly assumed:

```text
/opt/buzz/utility-entrypoint.sh: line 64: sed: command not found
```

The exact-label cleanup completed and removed all resources for
`buzz-disp-br-1785594761_32362`.

### MinIO credential entrypoint and backup/restore integration green

Commands:

```text
sh -n lib/buzz-deploy/utility_entrypoint.sh
bash tests/unit/utility_runner_test.sh
bash tests/integration/backup_restore_test.sh
```

Result: all exited 0. The entrypoint parsed the 0400 mounted credential file
using POSIX shell built-ins. The real integration observed the running utility,
verified that its secret was absent from Docker inspection, host `/proc`
command-line metadata, and backup output, and found the secret only in the
defined `payload/config.env` archive component. Three structurally valid unsafe
archives were rejected without changing container, network, or volume identity
or any of four live sentinels. Destructive restore recovered PostgreSQL, Redis,
MinIO, and Git, including Redis persistence after a container recreation, with
exact-label zero-leak cleanup.

### Public-TLS Caddy readiness race red

Command: `bash tests/integration/exposure_public_tls_test.sh`

Result: exit 4. Compose had reported both relay and Caddy healthy, but the
test's immediate single HTTP request failed before reaching the topology
transition:

```text
[ERROR] Caddy proxy to relay on http://127.0.0.1:31871/_readiness failed
```

All exact-label disposable resources were then removed successfully.

### Public-TLS transition integration green

Command: `bash tests/integration/exposure_public_tls_test.sh`

Result: exit 0. A bounded proxy-readiness poll proved Caddy routing, the
public-to-local transition required explicit consent, Caddy was removed, the
relay became loopback-only, and exact-label cleanup removed all six volumes.

### Active-A upgrade recovery integration green

Command: `bash tests/integration/upgrade_test.sh`

Result: exit 0. The test seeded PostgreSQL, Redis, MinIO, and Git under immutable
active A, checked out a target B with an invalid PostgreSQL digest, and observed
the expected pull failure. The pre-upgrade archive embedded A's exact lock,
the active lock remained byte-identical to A, A returned healthy, and the
journal recorded `RECOVERED_ACTIVE`. Ordinary `up` was refused while that
journal existed. Restoring the A-bound archive while B remained checked out
cleared the journal and recovered all four sentinels, including Redis after a
container restart; exact-label cleanup leaked no resources.

### Exact utility capability provenance red

Command: `bash tests/contracts/lock_test.sh`

Result: exit 1. The runtime failure had proved the pinned MinIO client does not
contain `sed`, but the lock still claimed that capability:

```text
AssertionError: minio_client capability set is not exact: ['sh', 'sed', 'mc']
```

### Operation-lock cleanup reporting red

Command: `bash tests/unit/common_test.sh`

Result: exit 1. A fixture `flock -u` failure was discarded by explicit lock
release:

```text
FAIL: Explicit operation-lock release suppressed its cleanup failure.
status=0 output=
```

### Exact capability and operation-lock cleanup green

Commands:

```text
bash tests/unit/common_test.sh
bash tests/contracts/lock_test.sh
bash tests/unit/archive_protocol_test.sh
```

Result: all exited 0. The exact MinIO client capability set now reflects the
runtime-proven `sh` and `mc` surface. Explicit unlock failures return 4, while
unlock failures during an existing failure are reported without replacing the
primary exit status.

### First-start Docker inventory failure red

Command: `bash tests/unit/lifecycle_test.sh`

Result: exit 1. When both Docker resource queries returned fixture status 42,
the first-start path treated the unavailable inventory as empty and started:

```text
FAIL: ... ./buzz-deploy up exited with status 0, expected 4
```

### First-start Docker inventory failure green

Command: `bash tests/unit/lifecycle_test.sh`

Result: exit 0. First start now returns 4 before Docker/state mutation if
either the exact-project container inventory or volume inventory cannot be
queried; all existing lifecycle guard cases remained green.

### Post-audit static gate green

Command: `./tests/run-static.sh`

Result: exit 0 after exact capability, lock-cleanup, first-start inventory, CLI
help, and documentation changes. Syntax, all contracts, all unit scripts, and
static doctor passed. ShellCheck remained unavailable and is not claimed.

### Final arm64 isolated-daemon gate green

Command: `bash tests/integration/arm64_emulation_test.sh`

Result: exit 0. A dedicated daemon at a unique `/tmp/buzz-isolated-dockerd.*`
socket/data/exec root executed every locked runtime and utility image as arm64
under QEMU, rendered the arm64 Compose topology, reported all probes successful,
and confirmed the shared Docker image IDs were unchanged before cleanup.

### Final native individual integration gates green

Commands, in required order after the arm64 gate:

```text
bash tests/integration/fresh_local_test.sh
bash tests/integration/backup_restore_test.sh
bash tests/integration/exposure_public_tls_test.sh
bash tests/integration/upgrade_test.sh
```

Result: every command exited 0 on the final implementation. Each reported its
expected runtime proof and exact-label zero-leak cleanup. The upgrade case's
invalid target digest failure was intentional and the enclosing test exited 0
only after active-A recovery and four-store validation succeeded.

### Aggregate integration gate green

Command: `./tests/run-integration.sh`

Result: exit 0. The aggregate reran arm64, backup/restore, public-TLS,
fresh-local, and upgrade integrations and ended with:

```text
PASS: Docker integration tests completed!
```

Its independent post-suite exact-label assertion found no `buzz-disp-*` or
`buzz-ci-*` container, volume, or network.

### Exact residual Docker forensic query

Commands:

```text
docker ps -a --format '{{.ID}} {{.Names}} {{.Label "com.docker.compose.project"}} {{.Status}}' | awk '$3 ~ /^buzz-(disp|ci)-/'
docker volume ls --format '{{.Name}} {{.Label "com.docker.compose.project"}}' | awk '$2 ~ /^buzz-(disp|ci)-/'
docker network ls --format '{{.ID}} {{.Name}} {{.Label "com.docker.compose.project"}}' | awk '$3 ~ /^buzz-(disp|ci)-/'
docker ps -a --filter label=com.docker.compose.project --format '{{.ID}} {{.Names}} {{.Label "com.docker.compose.project"}} {{.Status}}'
docker volume ls --filter label=com.docker.compose.project --format '{{.Name}} {{.Label "com.docker.compose.project"}}'
docker network ls --filter label=com.docker.compose.project --format '{{.ID}} {{.Name}} {{.Label "com.docker.compose.project"}}'
find /tmp -maxdepth 1 -name 'buzz-isolated-dockerd.*' -print
pgrep -af '^(/usr/bin/)?dockerd .*buzz-isolated-dockerd'
```

Result: disposable containers/volumes/networks, all Compose containers and
networks, isolated daemon paths, and isolated daemon processes were empty.
The only Compose-labeled resources were the four pre-existing baseline volumes:

```text
buzz-test-debug_buzz-git-data buzz-test-debug
buzz-test-debug_buzz-minio-data buzz-test-debug
buzz-test-debug_buzz-postgres-data buzz-test-debug
buzz-test-debug_buzz-redis-data buzz-test-debug
```

No `buzz-prod` resource existed.

### MinIO child-process argv red

Command: `bash tests/unit/utility_runner_test.sh`

Result: exit 1. A final security audit detected that the fixed shell entrypoint
still invoked `mc alias set` with credentials as child-process arguments:

```text
FAIL: MinIO entrypoint passes credentials through a child process argument vector
```

### Disposable helper / aggregate CI prerequisite red

Command: `bash tests/unit/docker_test_boundary_test.sh`

Result: exit 1. The independent test-truth review found native integration
helper containers outside the exact disposable-project label boundary; after
that is corrected, the same focused test also checks that an aggregate CI job
which includes the arm64 runtime proof installs QEMU first.

```text
FAIL: tests/integration/backup_restore_test.sh launches an unlabeled raw Docker helper container.
```

### MinIO child-process argv focused green

Commands:

```text
sh -n lib/buzz-deploy/utility_entrypoint.sh && bash tests/unit/utility_runner_test.sh
bash tests/integration/backup_restore_test.sh
```

Results: both exit 0. The unit contract rejects `mc alias set`; the real
backup/restore drill observed a fixed `mc mirror` init argv, checked Docker
metadata and `/proc/<pid>/cmdline` for the fixture secret, and completed the
four-store destructive restore.

```text
PASS: Utility runner enforces fixed-operation, secret-safe container metadata and transaction-scoped credentials.
PASS: Disposable Docker Integration Backup & Destructive Restore verified with zero resource leaks.
```

### Disposable helper / aggregate CI prerequisite focused green

Command: `bash tests/unit/docker_test_boundary_test.sh`

Result: exit 0 after routing every filesystem helper container through a
shared exact-project-labeled runner and declaring QEMU setup in the aggregate
CI job.

```text
PASS: Docker helper containers and aggregate CI use explicit isolation prerequisites.
```

### Compose-secret argv / credential cleanup red

Command: `bash tests/unit/utility_runner_test.sh`

Result: exit 1. The review found that fully interpolated Compose JSON was
passed to Python in host argv and that the credential lifecycle lacked an
always-run cleanup trap.

```text
FAIL: Interpolated Compose JSON, including secrets, is passed through Python argv
```

### Local RestorePlan compatibility / Compose barrier red

Command: `bash tests/unit/restore_plan_test.sh`

Result: exit 1. A same-lock/mode archive compatibility path had no enforced
comparison to the local plan's store parameters, and only the archive evidence
configuration was rendered before the mutation barrier.

```text
FAIL: Restore does not render both archive evidence and local target Compose before mutation
```

### Compose-secret argv / credential cleanup focused green

Command: `bash -n lib/buzz-deploy/utility_runner.sh && bash tests/unit/utility_runner_test.sh`

Result: exit 0. Compose JSON now streams only through stdin, Python argv contains
only non-secret resource selectors, and the transaction-scoped credential
directory is owned by an EXIT/INT/TERM cleanup trap.

```text
PASS: Utility runner unit tests passed.
```

### Local RestorePlan compatibility / Compose barrier focused green

Commands:

```text
bash tests/unit/restore_plan_test.sh
bash tests/unit/restore_test.sh
```

Results: both exit 0. Archive stores must exactly match local plan stores, the
local config hash must remain unchanged, and both archive-evidence and actual
local-target Compose renders succeed before mutation.

```text
PASS: Local restore plan unit tests passed.
PASS: Restore module unit tests verified.
```

### Post-review checkpoint static green

Command: `./tests/run-static.sh`

Result: exit 0 after the local-plan, secret transport, helper-label, and CI
prerequisite corrections. Bash syntax, contracts, all unit tests, and static
doctor passed. ShellCheck was unavailable locally and is not claimed.

```text
PASS: All static tests passed successfully!
```

### Partial destructive restore resume red

Command: `bash tests/unit/restore_test.sh`

Result: exit 2. With a `RECOVERY_REQUIRED` journal and preserved staging path,
the supported restore CLI still had no resume operation.

```text
[ERROR] Unexpected argument: --resume
```

### Reconfigure live-topology convergence red

Command: `bash tests/unit/init_test.sh`

Result: exit 1. Reconfigure committed the new env/state without reconciling
the live containers or establishing a transition journal.

```text
FAIL: Reconfigure committed config without reconciling the live topology
```

### Immutable active-A runtime bundle red

Command: `bash tests/unit/upgrade_test.sh`

Result: exit 1. Initial activation preserved the lock but not the Compose/config
bundle needed to reconstruct A after a post-start target-B failure.

```text
FAIL: Initial activation did not preserve an immutable runtime bundle for A recovery
```

### Early isolated-daemon cleanup red

Command: `bash tests/contracts/arm64_isolation_test.sh`

Result: exit 1. Cleanup had no bounded signal path for a live dockerd launcher
that failed before creating its pidfile.

```text
FAIL: isolated-daemon cleanup cannot stop an early launcher without a pidfile
```
