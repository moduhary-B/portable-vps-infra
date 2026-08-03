#!/usr/bin/env bash
# ============================================================
#  restore-db.sh — накатить дамп БД в работающий postgres-контейнер.
#  Вызывается из restore.sh, но можно и отдельно.
#  Требует: контейнер postgres запущен, дамп лежит в ${DATA_ROOT}/_pgdump.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env

DATA_ROOT="${DATA_ROOT:-/srv/data}"
DUMP_FILE="${DATA_ROOT}/_pgdump/dumpall.sql.gz"

[[ -f "$DUMP_FILE" ]] || die "нет дампа: $DUMP_FILE (сначала restic restore)"

docker ps --format '{{.Names}}' | grep -qx postgres \
  || die "контейнер postgres не запущен (make deploy-core)"

info "жду готовности postgres..."
for _ in $(seq 1 30); do
  if docker exec postgres pg_isready -U "${POSTGRES_USER}" >/dev/null 2>&1; then break; fi
  sleep 1
done

info "накатываю дамп в postgres..."
gunzip -c "$DUMP_FILE" | docker exec -i postgres psql -U "${POSTGRES_USER}" -d postgres >/dev/null
ok "база восстановлена из $DUMP_FILE"
