#!/usr/bin/env bash
# Back up the Metabase application database. Keeps 14 days.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
set -a; . ./.env; set +a
DEST="${BACKUP_DIR:-/backup}"
mkdir -p "$DEST"; chmod 700 "$DEST"
OUT="$DEST/promotion_$(date +%F_%H%M).dump"
docker exec metabase-postgres pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB" > "$OUT"
# verify the archive is readable before trusting it
docker run --rm -v "$OUT:/d.dump:ro" postgres:15 pg_restore -l /d.dump >/dev/null
echo "$(date -Is) ok $OUT ($(stat -c%s "$OUT") bytes)"
find "$DEST" -name 'promotion_*.dump' -mtime +14 -delete
