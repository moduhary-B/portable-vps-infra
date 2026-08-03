#!/usr/bin/env bash
# ============================================================
#  lib.sh — общие функции для всех скриптов.
#  Подключение:  source "$(dirname "$0")/lib.sh"
#  Прямой вызов: bash scripts/lib.sh decrypt
# ============================================================
set -euo pipefail

# Корень репозитория (родитель каталога scripts/)
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Сборки БЕЗ BuildKit-аттестаций. Иначе образ становится OCI image index
# (image + attestation), а registry garbage-collect --delete-untagged НЕ обходит
# индекс и удаляет слои тегнутого образа -> на новом сервере docker pull падает
# (registry отдаёт манифест без блобов). Простой манифест GC сохраняет корректно.
export BUILDX_NO_DEFAULT_ATTESTATIONS=1

# --- Логирование ---
_c_reset='\033[0m'; _c_blue='\033[34m'; _c_yellow='\033[33m'; _c_red='\033[31m'; _c_green='\033[32m'
info()  { echo -e "${_c_blue}[i]${_c_reset} $*"; }
ok()    { echo -e "${_c_green}[+]${_c_reset} $*"; }
warn()  { echo -e "${_c_yellow}[!]${_c_reset} $*" >&2; }
err()   { echo -e "${_c_red}[x]${_c_reset} $*" >&2; }
die()   { err "$*"; exit 1; }

# Проверка наличия команды
require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "не найдена команда: $1"
}

# --- Безопасная загрузка env-файлов (без shell-интерпретации значений) ---
# Парсим построчно KEY=VALUE, экспортируем. Комментарии и пустые строки игнор.
load_env_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    local key="${line%%=*}"
    local val="${line#*=}"
    key="$(echo "$key" | xargs)"   # trim
    [[ -z "$key" ]] && continue
    export "$key=$val"
  done < "$f"
}

# Загрузить config.env + .env (оверрайд) + .env.runtime (секреты)
load_env() {
  load_env_file "$REPO_ROOT/config.env"
  load_env_file "$REPO_ROOT/.env"
  load_env_file "$REPO_ROOT/.env.runtime"
}

# Аргументы --env-file для docker compose (только существующие файлы).
# Использование:  docker compose $(compose_env_args) -f ... up -d
compose_env_args() {
  local args="--env-file $REPO_ROOT/config.env"
  [[ -f "$REPO_ROOT/.env" ]] && args+=" --env-file $REPO_ROOT/.env"
  [[ -f "$REPO_ROOT/.env.runtime" ]] && args+=" --env-file $REPO_ROOT/.env.runtime"
  echo "$args"
}

# --- Вторая полоса: какой пользователь хоста владеет home-инструментами ---
# HOST_USER задаётся в config.env (по умолчанию root — аккаунт, который ты
# получаешь на свежем VPS). Его home — корень захвата второй полосы.
host_user() {
  load_env_file "$REPO_ROOT/config.env"
  [[ -f "$REPO_ROOT/.env" ]] && load_env_file "$REPO_ROOT/.env"
  echo "${HOST_USER:-root}"
}
host_home() {
  local u h
  u="$(host_user)"
  h="$(getent passwd "$u" 2>/dev/null | cut -d: -f6)"
  if [[ -z "$h" ]]; then
    [[ "$u" == "root" ]] && h="/root" || h="/home/$u"
  fi
  echo "$h"
}

# --- Рендер cloudflared/config.yml -> config.rendered.yml ---
# Контейнер cloudflared монтирует ИМЕННО config.rendered.yml. Все, кто меняет
# config.yml (subdomain.sh) ИЛИ поднимает core (deploy-core), обязаны перед
# рестартом туннеля вызвать этот рендер — иначе правки не подхватятся.
# Подставляются только ${DOMAIN} и ${CF_TUNNEL_ID} — оба НЕ секретны (config.env),
# поэтому sudo/.env.runtime тут не нужны.
render_cloudflared() {
  require_cmd envsubst
  load_env_file "$REPO_ROOT/config.env"
  [[ -f "$REPO_ROOT/.env" ]] && load_env_file "$REPO_ROOT/.env"
  export DOMAIN CF_TUNNEL_ID
  envsubst '${DOMAIN} ${CF_TUNNEL_ID}' \
    < "$REPO_ROOT/cloudflared/config.yml" \
    > "$REPO_ROOT/cloudflared/config.rendered.yml"
}

# --- Расшифровка секретов ---
# secrets.enc.yaml -> .env.runtime (плоские ключи) + cloudflared/credentials.json
decrypt_secrets() {
  require_cmd sops
  require_cmd yq
  local enc="$REPO_ROOT/secrets/secrets.enc.yaml"
  [[ -f "$enc" ]] || die "нет $enc (зашифруй секреты: make encrypt)"

  info "расшифровываю секреты (нужен age-ключ в SOPS_AGE_KEY_FILE)..."
  local dec; dec="$(mktemp)"
  trap 'rm -f "$dec"' RETURN
  sops --decrypt "$enc" > "$dec" || die "sops не смог расшифровать (проверь age-ключ)"

  # 1) tunnel credentials -> отдельный файл (его монтирует cloudflared)
  if yq -e '.TUNNEL_CREDENTIALS_JSON' "$dec" >/dev/null 2>&1; then
    yq -r '.TUNNEL_CREDENTIALS_JSON' "$dec" > "$REPO_ROOT/cloudflared/credentials.json"
    # 644, а не 600: контейнер cloudflared бежит под non-root uid и иначе не
    # прочитает примонтированный ro-файл (open: permission denied). Файл — на
    # доверенном хосте и в .gitignore, секрет туннеля наружу не торчит.
    chmod 644 "$REPO_ROOT/cloudflared/credentials.json"
    ok "cloudflared/credentials.json записан"
  fi

  # 2) остальные плоские ключи -> .env.runtime (без многострочных)
  yq -r '
    del(.TUNNEL_CREDENTIALS_JSON)
    | to_entries
    | map(select(.value | (type == "!!str" or type == "!!int" or type == "!!float" or type == "!!bool")))
    | .[]
    | .key + "=" + (.value | tostring)
  ' "$dec" > "$REPO_ROOT/.env.runtime"
  chmod 600 "$REPO_ROOT/.env.runtime"
  ok ".env.runtime записан ($(wc -l < "$REPO_ROOT/.env.runtime") переменных)"
}

# Позволяет вызвать функции напрямую: bash scripts/lib.sh decrypt
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  cmd="${1:-}"
  case "$cmd" in
    decrypt)           decrypt_secrets ;;
    render-cloudflared) render_cloudflared ;;
    host-user)         host_user ;;
    host-home)         host_home ;;
    *) echo "usage: bash scripts/lib.sh {decrypt|render-cloudflared|host-user|host-home}"; exit 1 ;;
  esac
fi
