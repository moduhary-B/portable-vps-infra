#!/usr/bin/env bash
# ============================================================
#  audit-volumes.sh — показывает монтирования всех контейнеров проекта
#  и подсвечивает те, у которых НЕТ ни одного volume/bind-mount
#  (кандидаты на потерю данных при пересоздании контейнера).
#
#  Это эвристика: контейнер без mounts не обязательно пишет на диск,
#  но это повод проверить вручную.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd docker

DATA_ROOT="${DATA_ROOT:-/srv/data}"

info "Аудит монтирований (ожидаемый DATA_ROOT: ${DATA_ROOT})"
echo

problems=0
for c in $(docker ps --format '{{.Names}}'); do
  mounts="$(docker inspect -f '{{range .Mounts}}{{.Type}}:{{.Source}}->{{.Destination}} {{end}}' "$c")"
  if [[ -z "$mounts" ]]; then
    err "  ${c}: НЕТ монтирований — проверь, не пишет ли он на диск!"
    problems=$((problems+1))
  else
    echo "  ${c}:"
    docker inspect -f '{{range .Mounts}}    - {{.Type}} {{.Source}} -> {{.Destination}} ({{if .RW}}rw{{else}}ro{{end}})
{{end}}' "$c"
  fi
done

echo
if [[ "$problems" -gt 0 ]]; then
  warn "Найдено контейнеров без монтирований: ${problems}"
  warn "Если сервис пишет файлы — добавь ему volume под ${DATA_ROOT} в compose."
else
  ok "Все контейнеры имеют монтирования."
fi
