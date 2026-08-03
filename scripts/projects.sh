#!/usr/bin/env bash
# ============================================================
#  projects.sh — управление проектами в новой модели «папка = проект».
#
#  Каждый проект живёт в projects/<name>/ и самодостаточен:
#    project.yml   — манифест для тулинга (enabled, kind, capture)
#    compose.yml   — runtime-определение (с лейблами infra.*)
#    Dockerfile    — опц., если код собирается из исходников
#    config/, код  — опц.
#
#  Команды:
#    projects.sh list                 список проектов (kind/enabled)
#    projects.sh up <name>            собрать+поднять один проект
#    projects.sh up-all               поднять все enabled, КРОМЕ ботов
#    projects.sh up-bots              поднять все enabled боты (kind=bot)
#    projects.sh down <name>          остановить проект
#    projects.sh new <name> --kind service|worker|bot [--port N] [--domain sub]
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd docker
require_cmd yq
load_env

PROJECTS_DIR="$REPO_ROOT/projects"
TEMPLATES_DIR="$REPO_ROOT/templates"

# Прочитать поле из project.yml (с дефолтом).
# Дефолт подставляется ТОЛЬКО когда ключ отсутствует (null/пусто). Оператор yq
# `//` тут нельзя: он коалесцирует и на false (mikefarah yq), из-за чего
# enabled:false читался бы как дефолт "true" и enabled:false-проекты ошибочно
# деплоились бы (cmd_up -> die на отсутствующем compose.yml).
pj_get() {
  local v
  v="$(yq -r "$2" "$PROJECTS_DIR/$1/project.yml" 2>/dev/null)"
  [[ -z "$v" || "$v" == "null" ]] && v="$3"
  echo "$v"
}

_compose() { docker compose $(compose_env_args) "$@"; }

cmd_list() {
  printf "%-20s %-10s %-9s %s\n" "PROJECT" "KIND" "ENABLED" "DOMAIN"
  for d in "$PROJECTS_DIR"/*/; do
    [[ -f "$d/project.yml" ]] || continue
    local name; name="$(basename "$d")"
    printf "%-20s %-10s %-9s %s\n" \
      "$name" "$(pj_get "$name" .kind service)" \
      "$(pj_get "$name" .enabled true)" "$(pj_get "$name" .domain -)"
  done
}

# Поднять проект. Режим:
#   build (по умолчанию)  — пересобрать из исходников (dev: ты поменял код).
#   image                 — взять образ из registry (миграция/replay: НЕ пересобирать,
#                           чтобы capture=image-проекты без исходников тоже поднялись).
cmd_up() {
  local name="${1:?usage: projects.sh up <name>}"
  local mode="${2:-build}"
  local cf="$PROJECTS_DIR/$name/compose.yml"
  [[ -f "$cf" ]] || die "нет $cf"
  if [[ "$mode" == "image" ]]; then
    info "поднимаю проект $name (образ из registry)..."
    _compose -f "$cf" up -d --pull always
  else
    info "поднимаю проект $name (build)..."
    _compose -f "$cf" up -d --build
  fi
  ok "проект $name поднят"
}

cmd_down() {
  local name="${1:?usage: projects.sh down <name>}"
  local cf="$PROJECTS_DIR/$name/compose.yml"
  [[ -f "$cf" ]] || die "нет $cf"
  _compose -f "$cf" down
  ok "проект $name остановлен"
}

# up-all [--bots-only|--no-bots]
# Боты при миграции поднимаются из registry-образа (mode=image): make deploy-bots
# вызывается на НОВОМ сервере после восстановления — исходников может не быть,
# пересборка не нужна и вредна. Не-боты через make deploy — dev-режим (build).
cmd_up_all() {
  local mode="${1:---no-bots}"
  local up_mode="build"
  [[ "$mode" == "--bots-only" ]] && up_mode="image"
  local any=0
  for d in "$PROJECTS_DIR"/*/; do
    [[ -f "$d/project.yml" ]] || continue
    local name kind enabled
    name="$(basename "$d")"
    kind="$(pj_get "$name" .kind service)"
    enabled="$(pj_get "$name" .enabled true)"
    [[ "$enabled" == "true" ]] || { info "пропускаю $name (enabled=false)"; continue; }
    case "$mode" in
      --bots-only) [[ "$kind" == "bot" ]] || continue ;;
      --no-bots)   [[ "$kind" != "bot" ]] || continue ;;
    esac
    cmd_up "$name" "$up_mode"
    any=1
  done
  [[ "$any" -eq 0 ]] && info "нет подходящих проектов для подъёма"
  return 0
}

# stop-writers — ОСТАНОВИТЬ (не удалять!) ботов и воркеров перед миграцией.
# stop, а НЕ down: контейнер обязан остаться, чтобы make snapshot захватил его
# образ/том и записал в running.yml (с restart-policy was_running=true он
# поднимется на новом сервере). down бы его потерял.
cmd_stop_writers() {
  local any=0
  for d in "$PROJECTS_DIR"/*/; do
    [[ -f "$d/project.yml" ]] || continue
    local name kind enabled cf
    name="$(basename "$d")"
    kind="$(pj_get "$name" .kind service)"
    enabled="$(pj_get "$name" .enabled true)"
    [[ "$enabled" == "true" ]] || continue
    [[ "$kind" == "bot" || "$kind" == "worker" ]] || continue
    cf="$PROJECTS_DIR/$name/compose.yml"
    [[ -f "$cf" ]] || continue
    info "стоп $kind: $name"
    _compose -f "$cf" stop || warn "не смог остановить $name"
    any=1
  done
  [[ "$any" -eq 0 ]] && info "нет enabled ботов/воркеров для остановки"
  ok "писатели (боты/воркеры) остановлены"
}

# Остановить все проекты (каждый — свой compose-проект). Используется make down.
cmd_down_all() {
  for d in "$PROJECTS_DIR"/*/; do
    [[ -f "$d/project.yml" ]] || continue
    local name cf
    name="$(basename "$d")"
    cf="$PROJECTS_DIR/$name/compose.yml"
    [[ -f "$cf" ]] || continue
    info "останавливаю проект $name"
    _compose -f "$cf" down || true
  done
  ok "все проекты остановлены"
}

cmd_new() {
  local name="${1:-}"; shift || true
  [[ -n "$name" ]] || die "usage: projects.sh new <name> --kind service|worker|bot [--port N] [--domain sub]"
  local kind="service" port="8000" domain=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --kind)   kind="$2"; shift 2 ;;
      --port)   port="$2"; shift 2 ;;
      --domain) domain="$2"; shift 2 ;;
      *) die "неизвестный флаг: $1" ;;
    esac
  done
  local tpl="$TEMPLATES_DIR/$kind"
  if [[ ! -d "$tpl" ]]; then
    local avail=""; for t in "$TEMPLATES_DIR"/*/; do avail+="$(basename "$t") "; done
    die "нет шаблона для kind=$kind ($tpl). Доступны: ${avail:-нет}"
  fi
  local dest="$PROJECTS_DIR/$name"
  [[ -e "$dest" ]] && die "проект $name уже существует ($dest)"
  [[ -z "$domain" ]] && domain="${name}.\${DOMAIN}"

  local name_uc; name_uc="$(echo "$name" | tr '[:lower:]-' '[:upper:]_')"
  info "создаю проект $name из шаблона $kind..."
  cp -r "$tpl" "$dest"
  # подстановка плейсхолдеров во всех файлах (порядок важен: __NAME_UC__ до __NAME__)
  grep -rl -e '__NAME_UC__' -e '__NAME__' -e '__PORT__' -e '__DOMAIN__' "$dest" 2>/dev/null | while read -r f; do
    sed -i \
      -e "s|__NAME_UC__|${name_uc}|g" \
      -e "s|__NAME__|${name}|g" \
      -e "s|__PORT__|${port}|g" \
      -e "s|__DOMAIN__|${domain}|g" "$f"
  done
  ok "проект создан: $dest"
  echo "Дальше:"
  echo "  1) положи свой код в $dest/ (замени скелет)"
  echo "  2) при необходимости добавь секреты в secrets.yaml -> make encrypt"
  echo "  3) подними: make deploy-project P=$name   (или make deploy)"
}

case "${1:-}" in
  list)     cmd_list ;;
  up)       shift; cmd_up "$@" ;;
  down)     shift; cmd_down "$@" ;;
  up-all)       shift; cmd_up_all --no-bots ;;
  up-bots)      shift; cmd_up_all --bots-only ;;
  stop-writers) shift; cmd_stop_writers ;;
  down-all)     shift; cmd_down_all ;;
  new)          shift; cmd_new "$@" ;;
  *) cat <<EOF
Управление проектами (модель «папка = проект»)

  projects.sh list
  projects.sh up <name> | down <name>
  projects.sh up-all       (все enabled, кроме ботов; build)
  projects.sh up-bots      (только боты; образ из registry)
  projects.sh stop-writers (стоп ботов+воркеров перед миграцией)
  projects.sh new <name> --kind service|worker|bot [--port N] [--domain sub]
EOF
    ;;
esac
