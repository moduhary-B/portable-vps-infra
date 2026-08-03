#!/usr/bin/env bash
# ============================================================
#  host-services.sh — АВТОЗАПУСК host-инструментов по host/services.yml.
#  (вторая полоса: то, что стоит на хосте вне docker).
#
#  Читает host/services.yml. Для каждого enabled:true генерирует и включает
#  systemd-юнит infra-<name>.service (User=владелец home, WorkingDirectory=dir,
#  ExecStart=exec, PATH с nvm-node, Restart=on-failure). Для сервисов с expose
#  пробрасывает поддомен через scripts/subdomain.sh.
#
#  Команды:
#    host-services.sh up         поднять все enabled (генерит юниты, enable+start)
#    host-services.sh down       погасить и удалить все юниты infra-*
#    host-services.sh dry        показать юниты, которые БЫ сгенерировались
#    host-services.sh list       статус юнитов infra-*
#
#  Нужен root (пишет /etc/systemd/system). Запускай через sudo.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd yq
load_env

SERVICES_FILE="${REPO_ROOT}/host/services.yml"
# На свежем сервере (если репо ещё без файла) — взять восстановленную копию.
[[ -f "$SERVICES_FILE" ]] || SERVICES_FILE="${DATA_ROOT:-/srv/data}/_host/services.yml"

UNIT_DIR="/etc/systemd/system"
UNIT_PREFIX="infra-"

# Владелец home-инструментов (HOST_USER из config.env) -> User= в юните;
# его nvm-node -> в PATH.
HOST_USER="$(host_user)"
HOST_HOME="$(host_home)"
NVM_BIN="$(ls -d "${HOST_HOME}/.nvm/versions/node/"*/bin 2>/dev/null | sort -V | tail -1 || true)"
UNIT_PATH="${NVM_BIN:+${NVM_BIN}:}${HOST_HOME}/.local/bin:${HOST_HOME}/.opencode/bin:/usr/local/bin:/usr/bin:/bin"

require_systemd() { command -v systemctl >/dev/null 2>&1 || die "нет systemctl — host-services работает только на systemd"; }

# yq-геттер поля i-го сервиса
svc() { yq -r ".services[$1].$2 // \"\"" "$SERVICES_FILE"; }

# Текст systemd-юнита для сервиса i
unit_text() {
  local name="$1" dir="$2" exec="$3"
  cat <<EOF
[Unit]
Description=infra host service: ${name}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${HOST_USER}
WorkingDirectory=${dir}
Environment=PATH=${UNIT_PATH}
Environment=HOME=${HOST_HOME}
# bash -c, чтобы PATH-резолв (nvm node) работал на любой версии systemd
ExecStart=/bin/bash -c 'exec ${exec}'
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

cmd_up() {
  require_systemd
  [[ -f "$SERVICES_FILE" ]] || { warn "нет $SERVICES_FILE — нечего поднимать"; return 0; }
  local n; n="$(yq '.services | length' "$SERVICES_FILE" 2>/dev/null || echo 0)"
  local i name enabled dir exec sub port access
  for ((i=0; i<n; i++)); do
    name="$(svc "$i" name)"; enabled="$(svc "$i" enabled)"
    [[ -z "$name" ]] && continue
    if [[ "$enabled" != "true" ]]; then
      info "[$name] enabled=false — пропускаю"
      continue
    fi
    dir="$(svc "$i" dir)"; exec="$(svc "$i" exec)"
    [[ -n "$dir" && -n "$exec" ]] || { warn "[$name] нет dir/exec — пропускаю"; continue; }
    local unit="${UNIT_DIR}/${UNIT_PREFIX}${name}.service"
    info "[$name] юнит -> $unit (User=${HOST_USER})"
    unit_text "$name" "$dir" "$exec" > "$unit"
    systemctl daemon-reload
    systemctl enable --now "${UNIT_PREFIX}${name}.service" >/dev/null 2>&1 \
      && ok "[$name] запущен" || warn "[$name] не удалось запустить (systemctl status ${UNIT_PREFIX}${name})"

    # expose: проброс наружу через туннель
    sub="$(svc "$i" expose.subdomain)"; port="$(svc "$i" expose.port)"; access="$(svc "$i" expose.access)"
    if [[ -n "$sub" && -n "$port" ]]; then
      local flag="--public"; [[ "$access" == "private" ]] && flag="--private"
      info "[$name] проброс ${sub} -> host:${port} (${access})"
      bash "$REPO_ROOT/scripts/subdomain.sh" add "$sub" "$port" "$flag" \
        || warn "[$name] subdomain.sh не удался (проверь CF-креды)"
    fi
  done
  ok "host-services: up завершён"
}

cmd_down() {
  require_systemd
  local u svc_name
  for u in "${UNIT_DIR}/${UNIT_PREFIX}"*.service; do
    [[ -e "$u" ]] || continue
    svc_name="$(basename "$u")"
    info "гашу $svc_name"
    systemctl disable --now "$svc_name" >/dev/null 2>&1 || true
    rm -f "$u"
  done
  systemctl daemon-reload || true
  ok "host-services: down завершён (юниты infra-* удалены)"
}

cmd_dry() {
  [[ -f "$SERVICES_FILE" ]] || die "нет $SERVICES_FILE"
  local n; n="$(yq '.services | length' "$SERVICES_FILE" 2>/dev/null || echo 0)"
  local i name enabled dir exec
  info "СУХОЙ ПРОГОН (юниты НЕ устанавливаются). User=${HOST_USER}, PATH=${UNIT_PATH}"
  for ((i=0; i<n; i++)); do
    name="$(svc "$i" name)"; enabled="$(svc "$i" enabled)"
    [[ -z "$name" ]] && continue
    dir="$(svc "$i" dir)"; exec="$(svc "$i" exec)"
    echo "########## ${UNIT_PREFIX}${name}.service (enabled=${enabled}) ##########"
    if [[ "$enabled" == "true" ]]; then
      unit_text "$name" "$dir" "$exec"
    else
      echo "# enabled=false -> юнит не создаётся"
    fi
    echo
  done
}

cmd_list() {
  require_systemd
  systemctl list-units --type=service --all "${UNIT_PREFIX}*" --no-pager 2>/dev/null || true
}

case "${1:-}" in
  up)   cmd_up ;;
  down) cmd_down ;;
  dry)  cmd_dry ;;
  list) cmd_list ;;
  *) echo "usage: host-services.sh {up|down|dry|list}"; exit 1 ;;
esac
