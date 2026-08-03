#!/usr/bin/env bash
# ============================================================
#  bootstrap.sh — запускается на ЧИСТОМ новом VPS (Debian/Ubuntu).
#  Идемпотентный: можно гонять повторно.
#
#  Шаги:
#    1) установить зависимости (docker, restic, sops, age, yq)
#    2) принять age-ключ (единственный bootstrap-секрет)
#    3) расшифровать секреты -> .env.runtime + cloudflared/credentials.json
#    4) restore.sh: restic restore + импорт томов + core + дамп БД
#    5) клонировать проекты из projects/repos.conf (build-from-source)
#    6) replay: поднять проекты по state/running.yml (БОТЫ отдельно!)
#
#  Registry localhost:5000 авто-insecure в Docker (подсеть 127.0.0.0/8),
#  поэтому /etc/docker/daemon.json трогать НЕ нужно.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ -f "$REPO_ROOT/config.env" ]] || die "нет config.env (должен приехать с git clone) — заполни его"

# --- 0. root ---
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  die "запусти через sudo: sudo bash scripts/bootstrap.sh"
fi

install_pkg() {
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

# --- 1. Зависимости ---
info "проверяю зависимости..."

# Свежий VPS на первой минуте загрузки крутит unattended-upgrades, который
# держит dpkg-lock. Любой apt-get иначе падает с "Could not get lock" и валит
# bootstrap (set -e). Глобально велим apt ЖДАТЬ освобождения локов до 10 минут —
# действует и на наши install_pkg, и на скрипт установки docker (get.docker.com),
# который дёргает apt внутри себя.
mkdir -p /etc/apt/apt.conf.d
echo 'DPkg::Lock::Timeout "600";' > /etc/apt/apt.conf.d/99lock-timeout

command -v curl >/dev/null || install_pkg curl
command -v git  >/dev/null || install_pkg git
command -v make >/dev/null || install_pkg make
command -v gettext >/dev/null || install_pkg gettext-base
command -v gzip >/dev/null || install_pkg gzip

if ! command -v docker >/dev/null; then
  info "ставлю docker..."
  curl -fsSL https://get.docker.com | sh
fi
docker compose version >/dev/null 2>&1 || install_pkg docker-compose-plugin

# restic на ХОСТ не ставим: restore.sh гоняет restic контейнерным образом
# (${RESTIC_IMAGE}), тем же, что backup — иначе apt-restic Ubuntu (0.12.1)
# не прочитает репозиторий v2, созданный новым restic.
command -v age    >/dev/null || install_pkg age

# sops (нет в стандартных репах старых дистрибутивов — ставим бинарь)
if ! command -v sops >/dev/null; then
  info "ставлю sops..."
  SOPS_VER="v3.9.1"
  curl -fsSL -o /usr/local/bin/sops \
    "https://github.com/getsops/sops/releases/download/${SOPS_VER}/sops-${SOPS_VER}.linux.amd64"
  chmod +x /usr/local/bin/sops
fi

# yq (mikefarah)
if ! command -v yq >/dev/null; then
  info "ставлю yq..."
  curl -fsSL -o /usr/local/bin/yq \
    "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64"
  chmod +x /usr/local/bin/yq
fi
ok "зависимости на месте"

# --- 2. age-ключ ---
AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
if [[ ! -f "$AGE_KEY_FILE" ]]; then
  mkdir -p "$(dirname "$AGE_KEY_FILE")"
  warn "Нужен приватный age-ключ (из менеджера паролей)."
  echo "Вставь строку 'AGE-SECRET-KEY-1...' и нажми Enter:"
  read -rs AGE_KEY
  echo "$AGE_KEY" > "$AGE_KEY_FILE"
  chmod 600 "$AGE_KEY_FILE"
  ok "age-ключ сохранён в $AGE_KEY_FILE"
fi
export SOPS_AGE_KEY_FILE="$AGE_KEY_FILE"

# --- 3. Расшифровка секретов ---
decrypt_secrets

# --- 4. Подготовка путей и восстановление ---
load_env
DATA_ROOT="${DATA_ROOT:-/srv/data}"
mkdir -p "$DATA_ROOT"

# Host-пользователь второй полосы: на свежем VPS его ещё нет — создаём ДО
# восстановления, чтобы chown home сработал и systemd-юниты завелись от него.
BOOT_HOST_USER="$(host_user)"
if [[ "$BOOT_HOST_USER" != "root" ]] && ! id "$BOOT_HOST_USER" >/dev/null 2>&1; then
  info "создаю host-пользователя ${BOOT_HOST_USER} (вторая полоса)..."
  useradd -m -s /bin/bash "$BOOT_HOST_USER" && ok "пользователь ${BOOT_HOST_USER} создан" \
    || warn "не смог создать ${BOOT_HOST_USER}"
fi

info "восстанавливаю данные из бэкапа..."
# FORCE_VOLUME_RESTORE=1: bootstrap — авторитетное восстановление снапшота.
# Если на сервере уже есть тома (повторный bootstrap / не до конца чистый VPS),
# их НАДО перезаписать содержимым снапшота, иначе тихо останутся старые данные.
# Защита от перезатирания живых томов остаётся у `make restore` (без FORCE).
FORCE_VOLUME_RESTORE=1 bash "$REPO_ROOT/scripts/restore.sh"

# Вернуть home host-пользователю (restic restore пишет файлы с uid из снапшота;
# на новом сервере uid может не совпасть — выравниваем владельца по имени).
BOOT_HOST_HOME="$(host_home)"
if [[ "$BOOT_HOST_USER" != "root" && -d "$BOOT_HOST_HOME" ]]; then
  chown -R "$BOOT_HOST_USER:$BOOT_HOST_USER" "$BOOT_HOST_HOME" 2>/dev/null \
    && ok "home ${BOOT_HOST_HOME} принадлежит ${BOOT_HOST_USER}" || true
fi

# --- 5pre. Гарантировать wildcard-DNS *.${DOMAIN} -> туннель (идемпотентно) ---
# Чтобы поддомены traefik-сервисов резолвились в туннель без ручных DNS-записей.
# best-effort: токен без прав DNS не должен валить bootstrap.
if [[ -n "${CF_API_TOKEN:-}" ]]; then
  info "проверяю wildcard-DNS *.${DOMAIN:-} -> туннель..."
  bash "$REPO_ROOT/scripts/subdomain.sh" wildcard || warn "wildcard-DNS не настроен (проверь права CF-токена)"
  # Прямой SSH по имени: переставить DNS-only ssh.${DOMAIN} на IP ЭТОГО сервера,
  # чтобы ssh root@ssh.${DOMAIN} работал сразу после переезда без смены строки.
  info "обновляю ssh-DNS ssh.${DOMAIN:-} -> IP этого сервера..."
  bash "$REPO_ROOT/scripts/subdomain.sh" ssh-dns || warn "ssh-DNS не настроен (проверь права CF-токена)"
fi

# --- 5. Клонировать проекты из projects/repos.conf ---
REPOS_CONF="$REPO_ROOT/projects/repos.conf"
if [[ -f "$REPOS_CONF" ]]; then
  # Настройка аутентификации GitHub, если задан токен в секретах
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    info "настраиваю аутентификацию GitHub через токен..."
    git config --global url."https://x-access-token:${GITHUB_TOKEN}@github.com/".insteadOf "https://github.com/"
    git config --global url."https://x-access-token:${GITHUB_TOKEN}@github.com/".insteadOf "git@github.com:"
    ok "аутентификация GitHub настроена"
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    read -r repo_url dest_path branch <<< "$line"
    [[ -z "$repo_url" || -z "$dest_path" ]] && continue
    branch="${branch:-main}"
    if [[ -d "$dest_path/.git" ]]; then
      info "обновляю $dest_path..."
      git -C "$dest_path" pull --ff-only origin "$branch" || warn "не смог обновить $dest_path"
    else
      info "клонирую $repo_url -> $dest_path..."
      mkdir -p "$(dirname "$dest_path")"
      git clone --branch "$branch" "$repo_url" "$dest_path" || warn "не смог клонировать $repo_url"
    fi
  done < "$REPOS_CONF"
  ok "проекты обновлены"
fi

# --- 6. Replay: поднять проекты по желаемому состоянию (core уже поднят в restore.sh) ---
STATE="${DATA_ROOT}/_state/running.yml"
declare -a BOTS_PENDING=()
if [[ -f "$STATE" ]]; then
  info "поднимаю проекты по желаемому состоянию ($STATE)..."
  while IFS='|' read -r name kind was_running; do
    [[ -z "$name" ]] && continue
    [[ "$was_running" == "true" ]] || continue
    if [[ "$kind" == "bot" ]]; then
      BOTS_PENDING+=("$name")   # боты стартуют отдельно после проверки core
      continue
    fi
    cf="$REPO_ROOT/projects/${name}/compose.yml"
    if [[ -f "$cf" ]]; then
      info "  поднимаю проект ${name}..."
      docker compose $(compose_env_args) -f "$cf" up -d --pull always \
        || warn "  не смог поднять ${name}"
    else
      warn "  нет compose у проекта ${name} (${cf}) — пропускаю"
    fi
  done < <(yq -r '.projects[] | [.name, (.kind // "service"), .was_running] | join("|")' "$STATE")
  ok "проекты подняты по running.yml"
else
  info "нет ${STATE} — пропускаю автоподъём проектов (первый запуск с нуля?)"
fi

# --- 7. ВТОРАЯ ПОЛОСА: host-инструменты ---
# Файлы инструментов (~/.opencode, ~/lindy2api, ~/.nvm, конфиги) уже вернулись
# из restic (restore.sh домонтировал /home). Осталось: доустановить системные
# пакеты по манифесту и поднять host-сервисы по host/services.yml.
HOST_MANIFEST="${DATA_ROOT}/_host/apt.list"
if [[ -f "$HOST_MANIFEST" ]]; then
  info "доустанавливаю системные пакеты по манифесту (_host/apt.list, best-effort)..."
  # Только имена пакетов в статусе install; ставим best-effort, ошибки не валят bootstrap.
  pkgs="$(awk '$2=="install"{print $1}' "$HOST_MANIFEST" | sed 's/:.*//' | sort -u | tr '\n' ' ')"
  [[ -n "$pkgs" ]] && (DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null 2>&1 \
    && ok "системные пакеты доустановлены" || warn "часть пакетов не встала (норм для другого дистрибутива)")
fi

if [[ -f "$REPO_ROOT/host/services.yml" || -f "${DATA_ROOT}/_host/services.yml" ]]; then
  info "поднимаю host-сервисы по services.yml (вторая полоса)..."
  bash "$REPO_ROOT/scripts/host-services.sh" up || warn "host-services up частично не удался"
fi

cat <<EOF

$(ok 'BOOTSTRAP завершён.')
Сейчас работает core (traefik, cloudflared, postgres, registry, backup)
плюс проекты из running.yml. Туннель поднят — сервисы доступны по прежним
доменам, DNS менять не нужно.

Проверь:
  make ps
  curl -I https://api.${DOMAIN:-example.com}
EOF

if [[ "${#BOTS_PENDING[@]}" -gt 0 ]]; then
  cat <<EOF

В running.yml есть боты: ${BOTS_PENDING[*]}
Запусти их ТОЛЬКО ПОСЛЕ остановки на старом сервере:
  make deploy-bots
EOF
fi
