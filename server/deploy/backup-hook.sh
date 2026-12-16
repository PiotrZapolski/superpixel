#!/usr/bin/env bash
# portal-backup hook of superpixel.run on nbg1-2 (issue #74). remote-deploy.sh links it as
# /etc/portal-backup.d/superpixel.sh when that directory exists. portal-backup runs it as root before
# restic and backs up the paths it prints, one per line. The live SQLite file is no consistent copy,
# so the hook first takes a snapshot (backup API) next to it in the volume.
# A failure exits non-zero, so the backup run reports it.
set -euo pipefail

CONTAINER=${CONTAINER:-superpixel-log}
VOLUME=${VOLUME:-server_superpixel_data}
REPO=${REPO:-/var/www/superpixel}

docker exec "$CONTAINER" python migrate.py snapshot /data/backup.db > /dev/null
dir=$(docker volume inspect -f '{{.Mountpoint}}' "$VOLUME")
[ -f "$dir/backup.db" ] || { echo "superpixel backup hook: no $dir/backup.db" >&2; exit 1; }
[ -f "$REPO/server/.env" ] || { echo "superpixel backup hook: no $REPO/server/.env" >&2; exit 1; }
echo "$dir/backup.db"
echo "$REPO/server/.env"
