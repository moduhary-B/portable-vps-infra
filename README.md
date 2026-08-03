# Portable VPS Infrastructure

Набор конфигураций и сценариев, с которыми сервер можно сохранить, перенести и
восстановить на новом VPS. Основная идея: инфраструктура не должна зависеть от
одного провайдера или от того, что владелец помнит порядок ручных команд.

## Из чего состоит перенос

```text
Git                         restic / S3
├─ Docker Compose           ├─ именованные volumes
├─ Traefik и Cloudflared    ├─ дамп PostgreSQL
├─ шаблоны проектов         ├─ registry с образами
└─ scripts/Makefile         └─ состояние и дополнительные пути
```

Cloudflare Tunnel создаёт исходящее соединение с edge, поэтому приложения не
требуют открытых 80/443 портов. Traefik маршрутизирует запросы к контейнерам.
Restic шифрует резервные копии и складывает их в любое S3-совместимое хранилище.

## Основные команды

```bash
make snapshot      # сохранить БД, volumes, образы и состояние
make migrate       # подготовить перенос
make bootstrap     # развернуть чистый VPS
make restore       # восстановить данные из restic
make projects      # поднять включённые проекты
```

Каждый проект — отдельная папка с `project.yml` и `compose.yml`. В `templates/`
есть заготовки для web-сервиса, worker и Telegram-бота.

## Первичная настройка

1. Отредактируйте безопасный `config.env`: домен, Cloudflare IDs, адрес restic и
   пути хранения. В репозитории лежат только значения-примеры.
2. Создайте локальный файл секретов:

```bash
cp secrets/secrets.example.yaml secrets/secrets.yaml
cp .sops.yaml.example .sops.yaml
```

3. Укажите свой age recipient в `.sops.yaml`, заполните `secrets.yaml` и при
   необходимости выполните `make encrypt`.
4. Запустите `make bootstrap` на чистом Linux VPS.

## Где лежат секреты

Открытые значения никогда не коммитятся:

- `secrets/secrets.yaml` — исходный файл;
- `secrets/secrets.enc.yaml` — локальная зашифрованная копия;
- `.env.runtime` — переменные для Compose после расшифровки;
- `cloudflared/credentials.json` — credentials туннеля;
- `.sops.yaml` и age private key.

В Git находятся только `.example`-шаблоны. Публичная версия также не содержит
реальных доменов, Cloudflare Account/Zone/Tunnel IDs, bucket names, registry
адресов, списков проектов и серверных путей.

## Проверка сценариев

```bash
bash -n scripts/*.sh
make help
```

Для реального восстановления сначала проверьте `make snapshot` и `make restore`
на отдельном тестовом VPS. Непроверенный backup — ещё не backup.
