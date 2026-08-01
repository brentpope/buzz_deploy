#!/bin/sh
# Fixed command surface for digest-pinned one-off utility containers.

set -eu

operation="${1:-}"

case "${operation}" in
  backup-redis)
    cp /target/volume/dump.rdb /target_host/redis.rdb
    chmod 0644 /target_host/redis.rdb
    ;;
  backup-minio-tar)
    cd /target_host/minio_raw
    tar -cf /target_host/payload/minio.objects.tar .
    chmod 0644 /target_host/payload/minio.objects.tar
    ;;
  backup-git)
    cd /target/volume
    tar -cf /target_host/git.volume.tar .
    chmod 0644 /target_host/git.volume.tar
    ;;
  backup-caddy-data)
    cd /target/volume
    tar -cf /target_host/caddy-data.volume.tar .
    chmod 0644 /target_host/caddy-data.volume.tar
    ;;
  backup-caddy-config)
    cd /target/volume
    tar -cf /target_host/caddy-config.volume.tar .
    chmod 0644 /target_host/caddy-config.volume.tar
    ;;
  restore-git)
    cd /target/volume
    tar -xf /target_host/git.volume.tar
    ;;
  restore-redis)
    rm -rf -- /target/volume/* /target/volume/.[!.]* /target/volume/..?*
    install -o 999 -g 1000 -m 0640 /target_host/redis.rdb /target/volume/dump.rdb
    install -d -o 999 -g 1000 -m 0750 /target/volume/appendonlydir
    install -o 999 -g 1000 -m 0640 /target_host/redis.rdb /target/volume/appendonlydir/appendonly.aof.1.base.rdb
    printf '%s\n' 'file appendonly.aof.1.base.rdb seq 1 type b' > /target/volume/appendonlydir/appendonly.aof.manifest
    chown 999:1000 /target/volume/appendonlydir/appendonly.aof.manifest
    chmod 0640 /target/volume/appendonlydir/appendonly.aof.manifest
    ;;
  restore-caddy-data)
    cd /target/volume
    tar -xf /target_host/caddy-data.volume.tar
    ;;
  restore-caddy-config)
    cd /target/volume
    tar -xf /target_host/caddy-config.volume.tar
    ;;
  extract-minio)
    cd /target_host/minio_extracted
    tar -xf /target_host/payload/minio.objects.tar
    ;;
  minio-backup|minio-restore)
    credential_file=/run/buzz-credentials/minio
    if [ ! -f "${credential_file}" ]; then
      echo "MinIO credential file is unavailable" >&2
      exit 64
    fi
    access_key=
    secret_key=
    bucket=
    extra_line=
    {
      IFS= read -r access_key || exit 64
      IFS= read -r secret_key || exit 64
      IFS= read -r bucket || exit 64
      if IFS= read -r extra_line; then
        echo "MinIO credential file has unexpected additional content" >&2
        exit 64
      fi
    } < "${credential_file}"
    if [ -z "${access_key}" ] || [ -z "${secret_key}" ] || [ -z "${bucket}" ]; then
      echo "MinIO credential file is incomplete" >&2
      exit 64
    fi
    export MC_CONFIG_DIR=/mc-config
    umask 077
    {
      printf '%s\n' '{'
      printf '%s\n' '  "version": "10",'
      printf '%s\n' '  "aliases": {'
      printf '%s\n' '    "myminio": {'
      printf '%s\n' '      "url": "http://minio:9000",'
      printf '      "accessKey": "%s",\n' "${access_key}"
      printf '      "secretKey": "%s",\n' "${secret_key}"
      printf '%s\n' '      "api": "S3v4",'
      printf '%s\n' '      "path": "auto"'
      printf '%s\n' '    }'
      printf '%s\n' '  }'
      printf '%s\n' '}'
    } > "${MC_CONFIG_DIR}/config.json"
    access_key=
    secret_key=
    if [ "${operation}" = "minio-backup" ]; then
      exec mc mirror "myminio/${bucket}" /staging/
    else
      exec mc mirror /staging/ "myminio/${bucket}"
    fi
    ;;
  *)
    echo "Unsupported utility operation" >&2
    exit 64
    ;;
esac
