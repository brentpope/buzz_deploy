# Release Blockers v2 Baseline

Captured at the start of the approved safety-redesign v2 implementation on
2026-08-01 UTC, before any source change.

## Immutable baseline

- Implementation branch: `fix/recovery-safety-v2`
- Baseline branch: `fix/runtime-redesign`
- Baseline HEAD: `edad50a4cb2593e46c7288f203f907e9bfcc0089`
- Original review: `/tmp/buzz-deploy-codex-final-review.md`
- Original review SHA-256: `073d7d454e0930ad1acb0c15c87089bb8c0e3ff0390ee9f7c7c3f03ce72302b0`
- Initial worktree status: clean
- Remote: `origin https://github.com/brentpope/buzz_deploy.git`
- Tracking state: `fix/recovery-safety-v2` and `fix/runtime-redesign` are local
  branches at the baseline commit and have no configured upstream.

The rejected implementation is preserved by the local non-release branch
`preserve/rejected-recovery-edad50a` at the exact baseline commit. This pointer
is not a release tag and must not be pushed or published as part of this work.

## Authorized scope

This work is local recovery/security implementation and disposable validation
only. It must not start or mutate `buzz-prod`, change public DNS or firewall
state, push commits, publish artifacts, or modify vendored `deploy/compose/`
content. Docker resources created by tests must carry disposable project labels,
and cleanup failures must remain visible.

## Initial Docker state

Docker client and server were both `29.6.2`. Exact read-only queries reported:

- Containers: none (`docker ps -a` returned no rows).
- Compose networks: none; only Docker defaults `bridge`, `host`, and `none`.
- Pre-existing volumes, all owned by Compose project `buzz-test-debug`:
  - `buzz-test-debug_buzz-git-data`
  - `buzz-test-debug_buzz-minio-data`
  - `buzz-test-debug_buzz-postgres-data`
  - `buzz-test-debug_buzz-redis-data`
- Shared image IDs present before implementation:
  - `sha256:38771f4f67150a974001367cafeb648a787cfc38f1d6156d2d021f9295ebf3d6` (`ghcr.io/block/buzz:<none>`)
  - `sha256:e7723ff73d963f5cc6d9c4643ea3d989527a402a319239054e9472a7fb9219a2` (`redis:<none>`)
  - `sha256:742f40ea20b9ff2ff31db5458d127452988a2164df9e17441e191f3b72252193` (`postgres:<none>`)
  - `sha256:5f5c8640aae01df9654968d946d8f1a56c497f1dd5c5cda4cf95ab7c14d58648` (`caddy:<none>`)
  - `sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0` (`tonistiigi/binfmt:latest`)
  - `sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc` (`alpine:3.20`)
  - `sha256:c3cbe1cc1aa588a64951ac6286e0df7b27fe2e6324b1001c619bb358770c0178` (`hello-world:latest`)
  - `sha256:14cea493d9a34af32f524e538b8346cf79f3321eff8e708c1e2960462bd8936e` (`minio/minio:<none>`)
  - `sha256:a7fe349ef4bd8521fb8497f55c6042871b2ae640607cf99d9bede5e9bdf11727` (`minio/mc:<none>`)
  - `sha256:beefdbd8a1da6d2915566fde36db9db0b524eb737fc57cd1367effd16dc0d06d` (`alpine:<none>`)

No resource name, label, or container matched `buzz-prod`. The listener snapshot
contained system services on ports 22, 25, 53, 2222, 5353, and 5355 plus two
unidentified pre-existing TCP listeners on 44295 and 45191. With no containers,
none was created by a Buzz deployment in this repository. No listener, DNS, or
firewall state was changed.

## Release posture

The authoritative failure report verdict is `REJECT`. This branch is not to be
called release-ready merely because implementation or tests complete. The
required independent security/recovery and test-truthfulness reviews remain
separate release gates.
