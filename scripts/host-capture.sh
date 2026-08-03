#!/usr/bin/env bash
# ============================================================
#  host-capture.sh — манифесты ВТОРОЙ ПОЛОСЫ (host-инструменты).
#  Запускается на ХОСТЕ из snapshot.sh ПЕРЕД restic-бэкапом.
#
#  Сами файлы инструментов (~/.opencode, ~/lindy2api, ~/.nvm, конфиги)
#  уезжают в restic как есть (BACKUP_EXTRA_PATHS=/home/greg). Здесь —
#  только то, что НЕ копируется побайтно и нужно для воспроизведения
#  системного окружения на новом сервере:
#    - apt.list           — системные пакеты (dpkg)        -> reinstall в bootstrap
#    - npm-global.list     — глобальные npm-пакеты            -> reinstall в bootstrap
#    - docker-images.list  — список образов (справочно)
#  Плюс кладём в _host/ копии host/services.yml и restic-excludes.txt,
#  чтобы они приехали на новый сервер вместе с бэкапом.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env

DATA_ROOT="${DATA_ROOT:-/srv/data}"
HOST_DIR="${DATA_ROOT}/_host"
mkdir -p "$HOST_DIR"

info "host-capture: манифесты -> ${HOST_DIR}"

# --- системные пакеты (best-effort) ---
if command -v dpkg >/dev/null 2>&1; then
  dpkg --get-selections > "${HOST_DIR}/apt.list" 2>/dev/null || warn "dpkg --get-selections не удался"
fi

# --- глобальные npm-пакеты (для справки/reinstall; nvm-node и так в home) ---
# Запускаем от владельца home (HOST_USER из config.env), если скрипт идёт под root.
HOST_USER="$(host_user)"
if [[ -n "$HOST_USER" && "$HOST_USER" != "root" ]]; then
  su - "$HOST_USER" -c 'command -v npm >/dev/null 2>&1 && npm -g ls --depth=0 2>/dev/null' \
    > "${HOST_DIR}/npm-global.list" 2>/dev/null || true
else
  (command -v npm >/dev/null 2>&1 && npm -g ls --depth=0 2>/dev/null) \
    > "${HOST_DIR}/npm-global.list" 2>/dev/null || true
fi

# --- образы docker (справочно) ---
docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
  | grep -v '<none>' > "${HOST_DIR}/docker-images.list" 2>/dev/null || true

# --- копия желаемого состояния хоста (едет в бэкап как fallback для restore,
#     до git clone). Активный excludes-файл монтируется в backup как /host. ---
[[ -f "${REPO_ROOT}/host/services.yml" ]] && cp "${REPO_ROOT}/host/services.yml" "${HOST_DIR}/services.yml"

ok "host-capture: готово (apt $(wc -l < "${HOST_DIR}/apt.list" 2>/dev/null || echo 0) пакетов, services.yml скопирован)"
