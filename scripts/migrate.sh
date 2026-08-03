#!/usr/bin/env bash
# ============================================================
#  migrate.sh prepare — запускается на СТАРОМ сервере перед переездом.
#  Гарантирует консистентный бэкап и отсутствие двойной записи:
#    1) останавливает ботов и воркеров (писателей в БД)
#       -> нет конфликта Telegram getUpdates и гонок записи
#    2) делает финальный бэкап (pg_dumpall + restic)
#    3) напоминает закоммитить изменения конфигов
#
#  После этого на новом сервере: make bootstrap, затем make deploy-bots.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd docker
load_env

ACTION="${1:-prepare}"

case "$ACTION" in
  prepare)
    warn "СТОП писателей: боты и воркеры будут остановлены на этом сервере."
    # Модель «папка=проект»: останавливаем enabled боты/воркеры по их compose
    # (stop, не down — контейнеры останутся для захвата в snapshot/running.yml).
    bash "$REPO_ROOT/scripts/projects.sh" stop-writers
    ok "боты и воркеры остановлены (БД больше не пишется)"

    info "финальный SNAPSHOT (образы -> registry, тома + дамп БД -> restic)..."
    bash "$REPO_ROOT/scripts/snapshot.sh"
    ok "финальный снапшот готов"

    # Подсказка про git
    if git -C "$REPO_ROOT" rev-parse >/dev/null 2>&1; then
      if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
        warn "есть незакоммиченные изменения конфигов — закоммить и запушь:"
        echo "    git -C $REPO_ROOT add -A && git -C $REPO_ROOT commit -m 'pre-migrate' && git push"
      fi
    fi

    cat <<EOF

$(ok 'Старый сервер готов к переезду.')
Дальше на НОВОМ сервере:
  1) git clone <repo> infra && cd infra
  2) make bootstrap        (config.env уже в репо, руками ничего не создаём)
  3) проверь: make ps && curl -I https://api.\${DOMAIN}
  4) make deploy-bots
Затем этот старый сервер можно гасить.
EOF
    ;;
  *)
    die "usage: migrate.sh prepare"
    ;;
esac
