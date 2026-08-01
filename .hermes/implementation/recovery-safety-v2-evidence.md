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
