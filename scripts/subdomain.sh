#!/usr/bin/env bash
# ============================================================
#  subdomain.sh — менеджер поддоменов поверх Cloudflare Tunnel.
#
#  Что делает add:
#    1) добавляет ingress-правило в cloudflared/config.yml
#       (<name>.${DOMAIN} -> http://host.docker.internal:<port>)
#    2) создаёт CNAME <name> -> <tunnel-id>.cfargotunnel.com (proxied)
#    3) для --private навешивает Cloudflare Access (доступ только тебе)
#       для --service дополнительно создаёт Access Service Token (для API)
#    4) перезапускает cloudflared (подхватить конфиг)
#    5) коммитит изменение конфига в git
#
#  Безопасность: сервис остаётся на localhost, порт наружу НЕ открывается.
#  Авторизация (--private) выполняется на edge Cloudflare ДО твоего сервера.
#
#  Использование:
#    subdomain.sh add opencode 3000 --private
#    subdomain.sh add blog 8080 --public
#    subdomain.sh add api 80 --public --service
#    subdomain.sh rm opencode
#    subdomain.sh list
#
#  Прямой SSH по имени (БЕЗ туннеля/cloudflared на клиенте):
#    subdomain.sh ssh-dns    # DNS-only A-запись ssh.${DOMAIN} -> публичный IP
#  Тогда ssh root@ssh.${DOMAIN} == ssh root@<ip> (порт 22). См. cmd_ssh_dns ниже.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd yq
require_cmd curl
require_cmd docker
load_env

CONFIG="$REPO_ROOT/cloudflared/config.yml"
CF_API="https://api.cloudflare.com/client/v4"

need_var() { [[ -n "${!1:-}" ]] || die "не задана переменная $1 (.env или секреты)"; }

cf() {
  # cf <METHOD> <PATH> [json-body]
  local method="$1" path="$2" body="${3:-}"
  local args=(-sS -X "$method" "${CF_API}${path}"
    -H "Authorization: Bearer ${CF_API_TOKEN}"
    -H "Content-Type: application/json")
  [[ -n "$body" ]] && args+=(--data "$body")
  curl "${args[@]}"
}

cf_check() {
  # проверка success в ответе CF API
  echo "$1" | yq -e '.success == true' >/dev/null 2>&1 \
    || { err "Cloudflare API error:"; echo "$1" | yq '.errors'; return 1; }
}

reload_tunnel() {
  # Контейнер монтирует config.rendered.yml — пере-рендерим ДО рестарта,
  # иначе свежее ingress-правило (мы его дописали в config.yml) не применится.
  render_cloudflared
  info "перезапускаю cloudflared..."
  docker compose $(compose_env_args) \
    -f "$REPO_ROOT/compose/core.yml" restart cloudflared >/dev/null 2>&1 || \
    warn "не смог перезапустить cloudflared (запущен ли core?)"
}

git_commit() {
  git -C "$REPO_ROOT" rev-parse >/dev/null 2>&1 || return 0
  git -C "$REPO_ROOT" add cloudflared/config.yml >/dev/null 2>&1 || true
  git -C "$REPO_ROOT" commit -m "subdomain: $1" >/dev/null 2>&1 || true
}

# ------------------------------------------------------------
cmd_add() {
  local name="${1:-}" port="${2:-}"; shift 2 || true
  local visibility="public" with_service="no"
  for arg in "$@"; do
    case "$arg" in
      --private) visibility="private" ;;
      --public)  visibility="public" ;;
      --service) with_service="yes" ;;
      *) die "неизвестный флаг: $arg" ;;
    esac
  done
  [[ -n "$name" && -n "$port" ]] || die "usage: subdomain.sh add <name> <port> [--private|--public] [--service]"

  need_var DOMAIN; need_var CF_API_TOKEN; need_var CF_ZONE_ID; need_var CF_TUNNEL_ID
  local fqdn="${name}.${DOMAIN}"
  local target="http://host.docker.internal:${port}"

  info "поддомен ${fqdn} -> ${target} (${visibility})"

  # 1) ingress в config.yml: удалить старое правило с таким hostname, добавить новое ПЕРЕД wildcard
  #    Храним hostname с литералом ${DOMAIN}, чтобы конфиг оставался домен-независимым.
  local host_literal="${name}.\${DOMAIN}"
  yq -i "del(.ingress[] | select(.hostname == \"${host_literal}\"))" "$CONFIG"
  yq -i ".ingress = [{\"hostname\": \"${host_literal}\", \"service\": \"${target}\"}] + .ingress" "$CONFIG"
  ok "ingress-правило добавлено в config.yml"

  # 2) CNAME -> туннель (proxied)
  local cname_target="${CF_TUNNEL_ID}.cfargotunnel.com"
  local existing; existing="$(cf GET "/zones/${CF_ZONE_ID}/dns_records?name=${fqdn}")"
  local rec_id; rec_id="$(echo "$existing" | yq -r '.result[0].id // ""')"
  local body
  body="$(printf '{"type":"CNAME","name":"%s","content":"%s","proxied":true}' "$fqdn" "$cname_target")"
  local resp
  if [[ -n "$rec_id" ]]; then
    resp="$(cf PUT "/zones/${CF_ZONE_ID}/dns_records/${rec_id}" "$body")"
  else
    resp="$(cf POST "/zones/${CF_ZONE_ID}/dns_records" "$body")"
  fi
  cf_check "$resp" && ok "DNS CNAME ${fqdn} -> ${cname_target}"

  # 3) Cloudflare Access для приватных
  if [[ "$visibility" == "private" ]]; then
    need_var CF_ACCOUNT_ID; need_var CF_ACCESS_EMAIL
    info "настраиваю Cloudflare Access (только ${CF_ACCESS_EMAIL})..."
    local app_body
    app_body="$(printf '{"name":"%s","domain":"%s","type":"self_hosted","session_duration":"24h"}' "$name" "$fqdn")"
    local app_resp app_id
    app_resp="$(cf POST "/accounts/${CF_ACCOUNT_ID}/access/apps" "$app_body")"
    if cf_check "$app_resp"; then
      app_id="$(echo "$app_resp" | yq -r '.result.id')"
      local pol_body
      pol_body="$(printf '{"name":"owner-only","decision":"allow","include":[{"email":{"email":"%s"}}]}' "$CF_ACCESS_EMAIL")"
      cf_check "$(cf POST "/accounts/${CF_ACCOUNT_ID}/access/apps/${app_id}/policies" "$pol_body")" \
        && ok "Access policy: доступ только ${CF_ACCESS_EMAIL}"

      if [[ "$with_service" == "yes" ]]; then
        info "создаю Access Service Token (для программного доступа)..."
        local tok_resp
        tok_resp="$(cf POST "/accounts/${CF_ACCOUNT_ID}/access/service_tokens" \
          "$(printf '{"name":"%s-svc"}' "$name")")"
        if cf_check "$tok_resp"; then
          warn "СОХРАНИ эти значения (secret показывается ОДИН раз):"
          echo "$tok_resp" | yq '.result | {"client_id": .client_id, "client_secret": .client_secret}'
          # добавим service-token к политике приложения
          local pol2
          pol2="$(printf '{"name":"svc-token","decision":"non_identity","include":[{"service_token":{"token_id":"%s"}}]}' \
            "$(echo "$tok_resp" | yq -r '.result.id')")"
          cf_check "$(cf POST "/accounts/${CF_ACCOUNT_ID}/access/apps/${app_id}/policies" "$pol2")" \
            && ok "service-token добавлен в политику"
        fi
      fi
    fi
  else
    info "публичный поддомен — Access не навешиваю"
  fi

  reload_tunnel
  git_commit "add ${fqdn} (${visibility})"
  ok "Готово: https://${fqdn}"
}

# ------------------------------------------------------------
cmd_rm() {
  local name="${1:-}"
  [[ -n "$name" ]] || die "usage: subdomain.sh rm <name>"
  need_var DOMAIN; need_var CF_ZONE_ID
  local fqdn="${name}.${DOMAIN}"
  local host_literal="${name}.\${DOMAIN}"

  # 1) убрать ingress
  yq -i "del(.ingress[] | select(.hostname == \"${host_literal}\"))" "$CONFIG"
  ok "ingress-правило удалено"

  # 2) удалить CNAME
  local rec_id
  rec_id="$(cf GET "/zones/${CF_ZONE_ID}/dns_records?name=${fqdn}" | yq -r '.result[0].id // ""')"
  if [[ -n "$rec_id" ]]; then
    cf_check "$(cf DELETE "/zones/${CF_ZONE_ID}/dns_records/${rec_id}")" && ok "DNS-запись удалена"
  fi

  # 3) удалить Access app, если есть
  if [[ -n "${CF_ACCOUNT_ID:-}" && -n "${CF_API_TOKEN:-}" ]]; then
    local app_id
    app_id="$(cf GET "/accounts/${CF_ACCOUNT_ID}/access/apps" \
      | yq -r ".result[] | select(.domain == \"${fqdn}\") | .id" | head -n1)"
    if [[ -n "$app_id" ]]; then
      cf_check "$(cf DELETE "/accounts/${CF_ACCOUNT_ID}/access/apps/${app_id}")" \
        && ok "Access-приложение удалено"
    fi
  fi

  reload_tunnel
  git_commit "rm ${fqdn}"
  ok "Поддомен ${fqdn} удалён"
}

# ------------------------------------------------------------
# Идемпотентно создать/обновить wildcard-CNAME *.${DOMAIN} -> туннель.
# Благодаря ему ЛЮБОЙ поддомен traefik-сервиса (hello.${DOMAIN} и т.п.)
# резолвится в туннель без отдельной DNS-записи на каждый сервис.
# Это разовая настройка зоны; на миграции — no-op (запись уже верна).
cmd_wildcard() {
  need_var DOMAIN; need_var CF_API_TOKEN; need_var CF_ZONE_ID; need_var CF_TUNNEL_ID
  local fqdn="*.${DOMAIN}"
  local target="${CF_TUNNEL_ID}.cfargotunnel.com"
  local all rec_id body resp
  all="$(cf GET "/zones/${CF_ZONE_ID}/dns_records?type=CNAME&per_page=100")"
  rec_id="$(echo "$all" | yq -r ".result[] | select(.name == \"${fqdn}\") | .id" | head -n1)"
  body="$(printf '{"type":"CNAME","name":"%s","content":"%s","proxied":true}' "$fqdn" "$target")"
  if [[ -n "$rec_id" ]]; then
    resp="$(cf PUT "/zones/${CF_ZONE_ID}/dns_records/${rec_id}" "$body")"
  else
    resp="$(cf POST "/zones/${CF_ZONE_ID}/dns_records" "$body")"
  fi
  cf_check "$resp" && ok "wildcard CNAME ${fqdn} -> ${target}"
}

# ------------------------------------------------------------
# Прямой SSH по постоянному имени, БЕЗ туннеля и cloudflared на клиенте.
# Идемпотентно создаёт/обновляет DNS-only A-запись ssh.${DOMAIN} -> публичный IP
# сервера. proxied:false обязателен — прокси Cloudflare возит только HTTP/HTTPS,
# «сырой» SSH через оранжевое облако не проходит. С серым облаком имя резолвится
# прямо в IP, и ssh root@ssh.${DOMAIN} идёт напрямую на порт 22 (== ssh root@<ip>).
# На переезде bootstrap зовёт это снова -> запись указывает на новый IP, строка
# подключения ssh.${DOMAIN} не меняется никогда.
cmd_ssh_dns() {
  need_var DOMAIN; need_var CF_API_TOKEN; need_var CF_ZONE_ID
  local fqdn="ssh.${DOMAIN}"
  local ip
  ip="$(curl -s --max-time 10 https://api.cloudflare.com/cdn-cgi/trace | sed -n 's/^ip=//p')"
  [[ -n "$ip" ]] || ip="$(curl -s --max-time 10 https://ifconfig.me 2>/dev/null)"
  [[ -n "$ip" ]] || die "не удалось определить публичный IP сервера"
  info "ssh-DNS: ${fqdn} -> ${ip} (DNS-only, прямой SSH на :22)"
  local existing rec_id body resp
  existing="$(cf GET "/zones/${CF_ZONE_ID}/dns_records?name=${fqdn}")"
  rec_id="$(echo "$existing" | yq -r '.result[0].id // ""')"
  # PUT по id полностью заменяет запись (включая type) -> если раньше тут был
  # proxied-CNAME на туннель, он корректно превратится в DNS-only A.
  body="$(printf '{"type":"A","name":"%s","content":"%s","proxied":false}' "$fqdn" "$ip")"
  if [[ -n "$rec_id" ]]; then
    resp="$(cf PUT "/zones/${CF_ZONE_ID}/dns_records/${rec_id}" "$body")"
  else
    resp="$(cf POST "/zones/${CF_ZONE_ID}/dns_records" "$body")"
  fi
  cf_check "$resp" && ok "A-запись ${fqdn} -> ${ip} (DNS-only). Подключение: ssh root@${fqdn}"
}

# ------------------------------------------------------------
cmd_list() {
  echo "Поддомены в cloudflared/config.yml:"
  yq -r '.ingress[] | select(has("hostname")) | "  " + .hostname + "  ->  " + .service' "$CONFIG"
}

# ------------------------------------------------------------
case "${1:-}" in
  add)      shift; cmd_add "$@" ;;
  rm)       shift; cmd_rm "$@" ;;
  wildcard) cmd_wildcard ;;
  ssh-dns)  cmd_ssh_dns ;;
  list)     cmd_list ;;
  *) cat <<EOF
Менеджер поддоменов (Cloudflare Tunnel)

  subdomain.sh add <name> <port> [--private|--public] [--service]
  subdomain.sh rm  <name>
  subdomain.sh list
  subdomain.sh ssh-dns                         # прямой SSH: ssh.${DOMAIN} -> IP

Примеры:
  subdomain.sh add opencode 3000 --private     # только ты (CF Access + 2FA)
  subdomain.sh add blog 8080 --public          # открыто всем
  subdomain.sh add api 80 --public --service   # + Service Token для API
  subdomain.sh ssh-dns                         # ssh root@ssh.${DOMAIN} == ssh root@<ip>
EOF
    ;;
esac
