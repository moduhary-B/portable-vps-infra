#!/bin/sh
# ============================================================
#  backup.sh — запускается ВНУТРИ контейнера backup (cron или вручную).
#  1) pg_dumpall (роли + все базы) -> ${DATA_ROOT}/_pgdump/dumpall.sql.gz
#  2) restic backup всего ${DATA_ROOT} (файлы сервисов + дамп) в S3
#  3) ротация старых снапшотов
#
#  Дамп кладём ВНУТРЬ ${DATA_ROOT}, поэтому один снапшот restic содержит
#  и базу, и файлы — восстановление атомарно.
# ============================================================
set -eu

DATA_ROOT="${DATA_ROOT:-/srv/data}"
DUMP_DIR="${DATA_ROOT}/_pgdump"
DUMP_FILE="${DUMP_DIR}/dumpall.sql.gz"

log() { echo "$(date '+%F %T') backup: $*"; }

mkdir -p "$DUMP_DIR"

# --- Инициализация репозитория restic при первом запуске ---
if ! restic snapshots >/dev/null 2>&1; then
  log "репозиторий не найден, инициализирую restic..."
  restic init
fi

# --- Дамп БД ---
log "pg_dumpall -> $DUMP_FILE"
pg_dumpall --clean --if-exists | gzip > "${DUMP_FILE}.tmp"
mv "${DUMP_FILE}.tmp" "$DUMP_FILE"

# --- Бэкап DATA_ROOT (файлы сервисов + дамп) + доп. пути (вторая полоса) ---
# BACKUP_EXTRA_PATHS — пробел-разделённый список доп. путей (должны быть
# смонтированы в контейнер backup тем же путём, см. compose/core.yml).
# RESTIC_EXCLUDE_FILE — список исключений (кэши/мусор), если задан и существует.
EXCLUDE_ARGS=""
if [ -n "${RESTIC_EXCLUDE_FILE:-}" ] && [ -f "${RESTIC_EXCLUDE_FILE}" ]; then
  EXCLUDE_ARGS="--exclude-file=${RESTIC_EXCLUDE_FILE}"
  log "exclude-file: ${RESTIC_EXCLUDE_FILE}"
fi
log "restic backup $DATA_ROOT ${BACKUP_EXTRA_PATHS:-}"
# shellcheck disable=SC2086
restic backup "$DATA_ROOT" ${BACKUP_EXTRA_PATHS:-} ${EXCLUDE_ARGS} --tag auto --host infra

# --- Ротация ---
# Снимаем ЗАВИСШИЕ (stale) локи перед forget: прерванный процесс (например
# убитый restore) оставляет в репозитории lock, из-за которого forget падает
# и валит весь migrate. `restic unlock` удаляет ТОЛЬКО мёртвые локи — активный
# бэкап с другого хоста не трогает (для этого нужен --remove-all, его НЕ даём).
restic unlock || true
log "ротация снапшотов"
restic forget \
  --keep-daily "${RESTIC_KEEP_DAILY:-7}" \
  --keep-weekly "${RESTIC_KEEP_WEEKLY:-4}" \
  --keep-monthly "${RESTIC_KEEP_MONTHLY:-6}" \
  --prune

log "готово"
restic snapshots --compact || true
