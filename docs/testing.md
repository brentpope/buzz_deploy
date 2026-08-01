# Testing and Quality Assurance Guide

The test gates cover immutable vendor contracts, restore non-mutation,
four-store recovery, active-A upgrade recovery, project isolation, and real
arm64 execution.

## Static and contract suite

```bash
./tests/run-static.sh
```

The suite runs Bash syntax checks, ShellCheck when it is installed, vendored
file/hash and exact lock-schema contracts, local/public Compose topology
contracts, archive protocol tests, and all unit scripts. A local run explicitly
reports when ShellCheck is unavailable; it must not be described as a lint pass
in that case.

## Disposable Docker integration suite

```bash
./tests/run-integration.sh
```

Each non-arm64 integration creates a copied installation root containing its
own config and `.buzz-deploy` state, generates a validated `buzz-disp-*` Compose
project, and uses high disposable ports. The production CLI ignores ambient
test, project, repository-root, and state-root overrides. Exact project labels
drive cleanup, and cleanup failures fail the test.

The real Docker scripts prove:

- `fresh_local_test.sh`: startup, health, loopback binding, volume persistence,
  and zero-leak cleanup.
- `backup_restore_test.sh`: secret-free utility metadata, exact archive v2,
  three unsafe-archive zero-mutation cases, PostgreSQL/Redis/MinIO/Git restore,
  and Redis AOF persistence after container recreation.
- `exposure_public_tls_test.sh`: Caddy proxy routing, explicit public-to-local
  consent, Caddy removal, and rendered loopback binding.
- `upgrade_test.sh`: an A-bound pre-upgrade archive, deterministic B failure,
  A restart and journal guard, restore under A while B remains checked out, and
  recovery of all four stores.
- `arm64_emulation_test.sh`: actual `linux/arm64` execution of every locked
  runtime and utility image under QEMU plus an arm64 Compose render.

## arm64 isolation prerequisites

The arm64 gate requires `sudo`, `dockerd`, Docker's `vfs` storage driver, and
registered QEMU/binfmt arm64 support. It starts a dedicated daemon with unique
socket, data root, and exec root; bridge and iptables are disabled. It snapshots
the shared daemon's image IDs before and after and never removes shared cached
images.

If the isolated daemon or QEMU prerequisite is unavailable, the gate fails
explicitly. It never downgrades the runtime proof to manifest-only validation.

Run an individual gate with:

```bash
bash tests/integration/arm64_emulation_test.sh
bash tests/integration/fresh_local_test.sh
bash tests/integration/backup_restore_test.sh
bash tests/integration/exposure_public_tls_test.sh
bash tests/integration/upgrade_test.sh
```

Passing these suites is evidence for review; it is not by itself a release
approval.
