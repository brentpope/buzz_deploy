# Operations Guide

## Lifecycle Commands

- **Start Stack**: `./buzz-deploy up`
- **Stop Stack**: `./buzz-deploy down`
- **Restart Stack**: `./buzz-deploy restart`
- **Check Status**: `./buzz-deploy status`
- **View Logs**: `./buzz-deploy logs [relay|postgres|redis|minio|caddy]`

## Membership Administration

`buzz_deploy` provides serial management of relay membership via upstream `buzz-admin`:

- **Add Member**: `./buzz-deploy members add <npub-or-hex> [--role member|admin]`
- **Remove Member**: `./buzz-deploy members remove <npub-or-hex> [--role member|admin]`
- **List Members**: `./buzz-deploy members list`

Membership mutations are executed serially to prevent race conditions in upstream storage.
