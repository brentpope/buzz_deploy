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
