#!/usr/bin/env bash
# ============================================================
#  restore.sh — восстановление из restic в ПРАВИЛЬНОМ порядке.
#    1) restic restore latest -> /  (вернётся ${DATA_ROOT} целиком:
#       _pgdump, _registry, _volumes, _state, файлы проектов)
#    2) импорт именованных томов из _volumes/*.tar — СТРОГО до старта
#       любых контейнеров, которые их монтируют (иначе пустой том
#       инициализируется и затирает восстановление)
#    3) поднять core (registry + postgres + traefik + cloudflared + backup)
#    4) дождаться registry и postgres healthy
#    5) накатить дамп БД (restore-db.sh)
#
#  Запускается из bootstrap.sh, либо вручную: make restore
#  (на ЖИВОМ сервере сначала останови проекты — импорт томов
#   защищён: непустые тома пропускаются, FORCE_VOLUME_RESTORE=1 — перезапись)
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd docker
load_env

[[ -n "${RESTIC_REPOSITORY:-}" ]] || die "RESTIC_REPOSITORY пуст (расшифрованы ли секреты? make decrypt)"
DATA_ROOT="${DATA_ROOT:-/srv/data}"
VOL_DIR="${DATA_ROOT}/_volumes"
REGISTRY_HOST="${REGISTRY_HOST:-localhost:5000}"
RESTIC_IMAGE="${RESTIC_IMAGE:-restic/restic:latest}"

# restic гоняем ТЕМ ЖЕ контейнерным образом, что и backup (см. config.env):
# репозиторий v2 от нового restic не читается старым apt-restic (0.12.1).
# Креды берём из окружения (load_env их экспортировал), DATA_ROOT монтируем
# тем же путём — restore latest --target / пишет снапшот /srv/data на хост.
#
# ВТОРАЯ ПОЛОСА: восстанавливаем и host-пути (BACKUP_EXTRA_PATHS, напр.
# /home/greg). Монтируем РОДИТЕЛЯ каждого пути (/home), чтобы restic воссоздал
# каталог с правильным владельцем (uid/gid сохраняются в снапшоте).
HOST_MOUNTS=()
for _p in ${BACKUP_EXTRA_PATHS:-}; do
  _parent="$(dirname "$_p")"
  HOST_MOUNTS+=( -v "${_parent}:${_parent}" )
done

restic() {
  docker run --rm \
    -e RESTIC_REPOSITORY -e RESTIC_PASSWORD \
    -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY \
    -v "${DATA_ROOT}:${DATA_ROOT}" \
    "${HOST_MOUNTS[@]+"${HOST_MOUNTS[@]}"}" \
    "$RESTIC_IMAGE" "$@"
}

# --- 1. restic restore (или genesis, если бэкапов ещё нет) ---
# Один и тот же bootstrap обслуживает ДВА сценария:
#   migration — в репозитории есть снапшот -> восстанавливаем всё.
#   genesis   — репозитория/снапшотов ещё нет (самый первый запуск системы)
#               -> инициализируем репозиторий и поднимаем ЧИСТЫЙ core.
GENESIS=0
info "проверяю доступ к restic-репозиторию..."
if restic snapshots >/dev/null 2>&1; then
  # || true: при 0 снапшотов grep даёт exit 1 -> под set -e/pipefail присваивание
  # бы убило скрипт. wc всё равно печатает 0.
  snap_count="$(restic snapshots --json 2>/dev/null | grep -o '"short_id"' | wc -l | tr -d ' ' || true)"
  if [[ "${snap_count:-0}" -eq 0 ]]; then
    GENESIS=1
    warn "репозиторий пуст (0 снапшотов) — режим GENESIS (первый запуск)"
  fi
else
  info "репозиторий недоступен/не инициализирован — пробую restic init..."
  if restic init >/dev/null 2>&1; then
    GENESIS=1
    ok "репозиторий инициализирован — режим GENESIS (первый запуск)"
  else
    die "нет доступа к restic-репозиторию (проверь S3-креды и RESTIC_PASSWORD)"
  fi
fi

if [[ "$GENESIS" == "1" ]]; then
  warn "GENESIS: нечего восстанавливать — пропускаю restore/импорт томов/дамп БД,"
  warn "         поднимаю чистый core. Дальше: создай проекты и сделай make snapshot."
else
  info "восстанавливаю последний снапшот в / (вернётся ${DATA_ROOT})..."
  restic restore latest --target /
  ok "файлы, дамп, _registry, _volumes восстановлены в ${DATA_ROOT}"
fi

# --- 2. Импорт именованных томов ДО старта потребителей ---
import_volumes() {
  [[ -d "$VOL_DIR" ]] || { info "нет ${VOL_DIR} — пропускаю импорт томов"; return 0; }
  shopt -s nullglob
  local tar vol
  for tar in "$VOL_DIR"/*.tar; do
    vol="$(basename "$tar" .tar)"
    # Защита живого сервера: непустой существующий том не трогаем без FORCE.
    if docker volume inspect "$vol" >/dev/null 2>&1 \
       && [[ -n "$(docker run --rm -v "$vol:/v" alpine sh -c 'ls -A /v 2>/dev/null | head -1')" ]]; then
      if [[ "${FORCE_VOLUME_RESTORE:-0}" != "1" ]]; then
        warn "том $vol уже существует и не пуст — пропускаю (FORCE_VOLUME_RESTORE=1 для перезаписи)"
        continue
      fi
    fi
    info "импорт тома $vol из $(basename "$tar")"
    docker volume create "$vol" >/dev/null
    docker run --rm -v "$vol:/v" -v "$VOL_DIR:/in:ro" alpine \
      sh -c "rm -rf /v/* /v/..?* /v/.[!.]* 2>/dev/null; tar xf /in/${vol}.tar -C /v"
  done
  shopt -u nullglob
}
import_volumes
ok "тома импортированы"

# --- 3. Поднять core (рендерит cloudflared, поднимает registry+postgres+...) ---
info "поднимаю core..."
make -C "$REPO_ROOT" deploy-core

# --- 4. Дождаться registry healthy (нужен для последующего docker pull проектов) ---
info "жду registry на ${REGISTRY_HOST}..."
for _ in $(seq 1 30); do
  if curl -fsS "http://${REGISTRY_HOST}/v2/" >/dev/null 2>&1; then break; fi
  sleep 1
done
curl -fsS "http://${REGISTRY_HOST}/v2/" >/dev/null 2>&1 \
  && ok "registry готов" \
  || warn "registry не ответил за 30с — образы проектов могут не подтянуться"

# --- 5. Накатить дамп БД (ждёт postgres внутри) ---
if [[ "$GENESIS" == "1" ]]; then
  info "GENESIS: дампа БД нет — postgres стартует с чистой базой"
else
  bash "$REPO_ROOT/scripts/restore-db.sh"
fi
ok "restore завершён"
