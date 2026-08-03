# projects/

Здесь живут твои проекты. **Один проект = одна папка** `projects/<name>/`,
самодостаточная и переносимая.

```
projects/myapp/
  project.yml     манифест для тулинга (enabled, kind, capture, domain, port)
  compose.yml     runtime-определение (с лейблами infra.managed/project/kind)
  Dockerfile      опц. — если код собирается из исходников
  config/, код    опц.
```

## Создать проект

```bash
make project-new ARGS="myapp --kind service --port 8000"
# или: --kind worker | --kind bot, --domain sub.example.com
```

Это копирует шаблон из `templates/<kind>/` с подстановкой имени/порта/домена.
Дальше:

1. Положи свой код в `projects/myapp/` (замени скелет).
2. Поставь `enabled: true` в `projects/myapp/project.yml`.
3. Если нужен секрет (например токен бота) — добавь в `secrets/secrets.yaml`
   и `make encrypt`.
4. Подними: `make deploy-project P=myapp` (или `make deploy` для всех enabled).

## Виды проектов (`kind`)

| kind | Сети | Особенности |
|------|------|-------------|
| `service` | edge + internal | веб/API через traefik (нужен `domain`, `port`) |
| `worker`  | internal | фоновый процесс/парсер, наружу не торчит |
| `bot`     | internal | Telegram polling; стартует ОТДЕЛЬНО (`make deploy-bots`) |

## Где хранить данные

**Правило:** всё, что должно пережить миграцию, кладём в **именованный том**
проекта (`<name>_data`, монтируется в `/app/data`) или в postgres.

| Что | Куда |
|-----|------|
| БД (postgres) | автоматически (pg_dumpall) |
| Файлы, загрузки, SQLite, кэш | именованный том `<name>_data` → `/app/data` |
| Временное, пересоздаётся само | куда угодно (не переедет) |

`make snapshot` выгружает все именованные тома управляемых контейнеров в
`${DATA_ROOT}/_volumes/*.tar` — попадают в restic-бэкап и переезжают сами.

## repos.conf (опционально)

`repos.conf` нужен, только если хочешь **пересобирать проект из отдельного
git-репозитория** на новом сервере (build-from-source). В обычном случае код
проекта едет внутри образа (registry) — отдельный репозиторий не требуется.

Формат:
```
# <repo-url>  <локальный путь>  <ветка>
git@github.com:you/my-bot.git   /srv/projects/my-bot    main
```
