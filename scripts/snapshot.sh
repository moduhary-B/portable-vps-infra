#!/usr/bin/env bash
# ============================================================
#  snapshot.sh — ПОЛНЫЙ портативный захват состояния сервера.
#  Запускается на ХОСТЕ (нужен доступ к docker): make snapshot.
#  Вызывается также из migrate.sh prepare перед переездом.
#
#  Что делает (по убыванию важности):
#    1) находит управляемые контейнеры по лейблу infra.managed=true
#    2) для каждого: пушит ОБРАЗ в свой registry (localhost:5000)
#         capture=image  (по умолч.) — tag+push готового образа
#         capture=commit (escape hatch) — docker commit -> push
#    3) экспортирует ИМЕНОВАННЫЕ тома контейнеров -> ${DATA_ROOT}/_volumes/*.tar
#       (без сжатия: restic сожмёт сам и сохранит дедуп)
#    4) пишет ЖЕЛАЕМОЕ состояние -> ${DATA_ROOT}/_state/running.yml (+ копия в repo state/)
#    5) registry garbage-collect (чтобы том реестра не рос безгранично)
#    6) делегирует дамп БД + restic-push контейнеру backup (reuse backup.sh)
#
#  Реальное «состояние» = образы + тома + дамп БД. Они уезжают одним
#  restic-снапшотом и поднимаются на новом сервере make bootstrap.
# ============================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd docker
load_env

REGISTRY_HOST="${REGISTRY_HOST:-localhost:5000}"
DEFAULT_CAPTURE="${DEFAULT_CAPTURE:-image}"
DATA_ROOT="${DATA_ROOT:-/srv/data}"
VOL_DIR="${DATA_ROOT}/_volumes"
STATE_DIR="${DATA_ROOT}/_state"
STATE_FILE="${STATE_DIR}/running.yml"
REPO_STATE="${REPO_ROOT}/state/running.yml"

mkdir -p "$VOL_DIR" "$STATE_DIR" "$(dirname "$REPO_STATE")"

# --- registry должен быть поднят (часть core) ---
info "проверяю registry на ${REGISTRY_HOST}..."
curl -fsS "http://${REGISTRY_HOST}/v2/" >/dev/null 2>&1 \
  || die "registry недоступен на ${REGISTRY_HOST} — подними core: make deploy-core"

# Инспект одного поля контейнера
ins() { docker inspect -f "$1" "$2" 2>/dev/null || echo ""; }

# Сборка мусора в registry — ТОЛЬКО offline (registry остановлен).
# КРИТИЧНО: garbage-collect на ЖИВОМ registry гонится с только что сделанными
# push'ами и удаляет блобы тегнутых образов -> на новом сервере docker pull
# падает "short read: expected N bytes but got 0: unexpected EOF" (метаданные
# есть, данных нет). Поэтому: stop registry -> GC одноразовым контейнером на тех
# же данных -> start. Конфиг берём из образа registry:2 (storage=/var/lib/registry).
gc_registry() {
  local data="${DATA_ROOT}/_registry"
  local img; img="$(ins '{{.Config.Image}}' registry)"; [[ -z "$img" ]] && img="registry:2"
  info "registry garbage-collect (offline: registry на время останавливается)..."
  docker stop registry >/dev/null 2>&1 || true
  docker run --rm -v "${data}:/var/lib/registry" "$img" \
    garbage-collect --delete-untagged /etc/docker/registry/config.yml >/dev/null 2>&1 \
    || warn "GC не выполнен (не критично)"
  docker start registry >/dev/null 2>&1 || warn "registry не стартовал после GC — подними core"
  for _ in $(seq 1 20); do
    curl -fsS "http://${REGISTRY_HOST}/v2/" >/dev/null 2>&1 && break; sleep 1
  done
}

# Множество уже выгруженных томов (чтобы не дублировать общий том)
declare -A SEEN_VOL=()

# Накопитель YAML с проектами
projects_yaml=""

# --- 1. Перечислить управляемые контейнеры (включая остановленные/упавшие) ---
mapfile -t CONTAINERS < <(docker ps -a --filter "label=infra.managed=true" --format '{{.Names}}')

if [[ "${#CONTAINERS[@]}" -eq 0 ]]; then
  warn "не найдено контейнеров с лейблом infra.managed=true"
  warn "(нечего пушить в registry; будет только дамп БД + restic-бэкап)"
fi

for c in "${CONTAINERS[@]}"; do
  [[ -z "$c" ]] && continue
  project="$(ins '{{ index .Config.Labels "infra.project" }}' "$c")"
  [[ -z "$project" ]] && project="$c"
  project="$(echo "$project" | tr '[:upper:]' '[:lower:]')"
  capture="$(ins '{{ index .Config.Labels "infra.capture" }}' "$c")"
  [[ -z "$capture" ]] && capture="$DEFAULT_CAPTURE"
  kind="$(ins '{{ index .Config.Labels "infra.kind" }}' "$c")"
  [[ -z "$kind" ]] && kind="service"   # service | worker | bot (bot стартует отдельно)
  image_id="$(ins '{{ .Image }}' "$c")"
  restart_policy="$(ins '{{ .HostConfig.RestartPolicy.Name }}' "$c")"
  state_running="$(ins '{{ .State.Running }}' "$c")"

  # Желаемое состояние: запущен СЕЙЧАС либо политика рестарта говорит "должен жить"
  # (крашлупящий в момент снапшота проект НЕ теряется при миграции).
  was_running="false"
  if [[ "$state_running" == "true" ]] || \
     [[ "$restart_policy" == "unless-stopped" || "$restart_policy" == "always" ]]; then
    was_running="true"
  fi

  target="${REGISTRY_HOST}/${project}:latest"

  # --- 2. Захват образа ---
  if [[ "$capture" == "commit" ]]; then
    info "[$project] commit контейнера -> $target (writable-слой, растит бэкап)"
    docker commit "$c" "$target" >/dev/null
  else
    info "[$project] push образа -> $target"
    docker tag "$image_id" "$target"
  fi
  docker push "$target" >/dev/null \
    || { err "[$project] push в registry не удался"; continue; }

  # --- 3. Экспорт именованных томов контейнера ---
  vols_list=""
  while IFS='|' read -r mtype mname msource _mdest; do
    [[ -z "$mtype" ]] && continue
    if [[ "$mtype" == "volume" && -n "$mname" ]]; then
      vols_list+="${mname} "
      if [[ -z "${SEEN_VOL[$mname]:-}" ]]; then
        info "[$project] экспорт тома $mname -> ${VOL_DIR}/${mname}.tar"
        docker run --rm \
          -v "${mname}:/v:ro" \
          -v "${VOL_DIR}:/out" \
          alpine sh -c "tar cf /out/${mname}.tar.tmp -C /v . && mv /out/${mname}.tar.tmp /out/${mname}.tar" \
          || err "[$project] не удалось выгрузить том $mname"
        SEEN_VOL[$mname]=1
      fi
    elif [[ "$mtype" == "bind" ]]; then
      case "$msource" in
        "${DATA_ROOT}"/*|"${DATA_ROOT}") : ;;  # уже попадёт в restic
        *) warn "[$project] bind-mount вне DATA_ROOT не захватывается: $msource (добавь в BACKUP_EXTRA_PATHS)";;
      esac
    fi
  done < <(docker inspect -f '{{range .Mounts}}{{.Type}}|{{.Name}}|{{.Source}}|{{.Destination}}{{"\n"}}{{end}}' "$c")

  # --- собрать YAML-запись проекта ---
  vols_yaml="[]"
  if [[ -n "${vols_list// }" ]]; then
    vols_yaml="[$(echo "$vols_list" | xargs | sed 's/ /, /g')]"
  fi
  projects_yaml+="  - name: ${project}"$'\n'
  projects_yaml+="    image: ${target}"$'\n'
  projects_yaml+="    kind: ${kind}"$'\n'
  projects_yaml+="    capture: ${capture}"$'\n'
  projects_yaml+="    restart_policy: ${restart_policy}"$'\n'
  projects_yaml+="    was_running: ${was_running}"$'\n'
  projects_yaml+="    volumes: ${vols_yaml}"$'\n'
done

# --- 4. Записать желаемое состояние ---
{
  echo "# Сгенерировано make snapshot — НЕ редактировать руками."
  echo "# Желаемое состояние: какие проекты должны быть подняты на новом сервере."
  echo "generated_at: \"$(date '+%F %T %Z')\""
  echo "registry_host: \"${REGISTRY_HOST}\""
  echo "projects:"
  if [[ -n "$projects_yaml" ]]; then printf '%s' "$projects_yaml"; fi
} > "$STATE_FILE"
cp "$STATE_FILE" "$REPO_STATE"
ok "состояние записано: $STATE_FILE (+ repo state/running.yml)"

# --- 5. Registry garbage-collect ---
gc_registry || warn "registry GC пропущен/не удался (не критично)"

# --- 5b. Вторая полоса: манифесты host-окружения + копии services.yml/excludes
#         в ${DATA_ROOT}/_host (ДО restic — backup.sh читает exclude-файл оттуда). ---
bash "$REPO_ROOT/scripts/host-capture.sh" || warn "host-capture не удался (вторая полоса частично)"

# --- 6. Дамп БД + restic push (reuse backup.sh внутри контейнера backup) ---
# SKIP_RESTIC=1 — локальный захват (образы в registry + тома в _volumes),
# БЕЗ дампа БД и без push в S3. Удобно для отладки/проверки, чтобы не трогать R2.
if [[ "${SKIP_RESTIC:-0}" == "1" ]]; then
  warn "SKIP_RESTIC=1 — пропускаю дамп БД и restic backup (локальный захват)"
  ok "SNAPSHOT (local) завершён: образы в registry, тома в ${VOL_DIR}, состояние в ${STATE_FILE}"
else
  info "дамп БД + restic backup (через контейнер backup)..."
  docker compose $(compose_env_args) -f "$REPO_ROOT/compose/core.yml" exec -T backup /scripts/backup.sh \
    || die "backup.sh внутри контейнера backup завершился с ошибкой"
  ok "SNAPSHOT завершён. Образы в registry, тома и дамп в restic."
fi
