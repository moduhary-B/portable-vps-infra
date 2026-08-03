# ============================================================
#  Портативная инфраструктура — точка управления
#  Все команды запускать ИЗ КОРНЯ репозитория на Linux-VPS.
#  На Windows только редактируешь/коммитишь, не запускаешь.
# ============================================================

SHELL := /usr/bin/env bash

# Переменные для docker compose. Источники по возрастанию приоритета:
#   config.env    — несекретная конфигурация (в git)
#   .env          — необязательный локальный оверрайд (не в git)
#   .env.runtime  — расшифрованные секреты (не в git, создаётся make decrypt)
# Значения с пробелами (cron) через --env-file не ломаются.
ENV_ARGS := --env-file config.env
ifneq (,$(wildcard .env))
ENV_ARGS += --env-file .env
endif
ifneq (,$(wildcard .env.runtime))
ENV_ARGS += --env-file .env.runtime
endif

COMPOSE := docker compose $(ENV_ARGS)

# Модель «папка = проект»: core и КАЖДЫЙ проект — отдельные compose-проекты.
# Поэтому управление (ps/down) идёт по core отдельно + проекты через projects.sh,
# а не объединённым списком -f (он создал бы один общий проект и не видел бы их).

.DEFAULT_GOAL := help

.PHONY: help bootstrap migrate restore snapshot deploy deploy-core deploy-projects \
        deploy-project deploy-bots projects project-new backup decrypt encrypt \
        subdomain dns-wildcard dns-ssh audit-volumes down ps logs render-cloudflared \
        host-up host-down host-list host-dry host-capture

help: ## Показать список команд
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| sort \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

bootstrap: ## Развернуть всё на ЧИСТОМ новом VPS (docker, секреты, restore, core)
	@bash scripts/bootstrap.sh

migrate: ## На СТАРОМ сервере: стоп писателей + финальный дамп + push в restic
	@bash scripts/migrate.sh prepare

restore: ## Накатить последний бэкап (БД + volume'ы) из restic
	@bash scripts/restore.sh

snapshot: ## ПОЛНЫЙ портативный захват: образы->registry + тома + дамп БД -> restic
	@bash scripts/snapshot.sh

deploy: deploy-core deploy-projects ## Поднять core + все enabled проекты (КРОМЕ ботов)

deploy-core: render-cloudflared ## Поднять core: traefik + cloudflared + postgres + registry + backup
	@$(COMPOSE) -f compose/core.yml up -d

render-cloudflared: ## Сгенерировать config.rendered.yml из config.yml (подстановка ${DOMAIN}/${CF_TUNNEL_ID})
	@bash scripts/lib.sh render-cloudflared

deploy-projects: ## Поднять все enabled проекты, КРОМЕ ботов
	@bash scripts/projects.sh up-all

deploy-project: ## Поднять один проект: make deploy-project P=<name>
	@bash scripts/projects.sh up $(P)

deploy-bots: ## Поднять Telegram-ботов (ОТДЕЛЬНО, только после проверки core!)
	@bash scripts/projects.sh up-bots

projects: ## Список проектов (kind / enabled / domain)
	@bash scripts/projects.sh list

project-new: ## Новый проект: make project-new ARGS="<name> --kind service --port 8000"
	@bash scripts/projects.sh new $(ARGS)

backup: ## Ручной бэкап БД + volume'ов прямо сейчас
	@$(COMPOSE) -f compose/core.yml exec backup /scripts/backup.sh

# --- Вторая полоса: host-инструменты (вне docker) ---
host-up: ## Поднять host-сервисы по host/services.yml (systemd-юниты infra-*)
	@sudo bash scripts/host-services.sh up

host-down: ## Погасить и удалить host-сервисы (юниты infra-*)
	@sudo bash scripts/host-services.sh down

host-list: ## Статус host-сервисов (infra-*)
	@sudo bash scripts/host-services.sh list

host-dry: ## Показать systemd-юниты, которые сгенерируются (без установки)
	@bash scripts/host-services.sh dry

host-capture: ## Пересобрать манифесты host-окружения (_host/apt.list и т.п.)
	@sudo bash scripts/host-capture.sh

decrypt: ## Расшифровать секреты в .env.runtime (нужен age-ключ)
	@bash scripts/lib.sh decrypt

encrypt: ## Зашифровать secrets/secrets.yaml -> secrets.enc.yaml
	@sops --encrypt secrets/secrets.yaml > secrets/secrets.enc.yaml \
		&& echo "OK: secrets.enc.yaml обновлён, можно коммитить"

subdomain: ## Поддомены: make subdomain ARGS="add opencode 3000 --private"
	@bash scripts/subdomain.sh $(ARGS)

dns-wildcard: ## Создать/обновить wildcard *.${DOMAIN} -> туннель (разовая настройка зоны)
	@bash scripts/subdomain.sh wildcard

dns-ssh: ## Прямой SSH по имени: DNS-only ssh.${DOMAIN} -> публичный IP (ssh root@ssh.${DOMAIN})
	@bash scripts/subdomain.sh ssh-dns

audit-volumes: ## Проверить, что все stateful-контейнеры пишут в named volumes
	@bash scripts/audit-volumes.sh

down: ## Остановить всё (проекты + core)
	@bash scripts/projects.sh down-all
	@$(COMPOSE) -f compose/core.yml down

ps: ## Статус контейнеров (core + проекты)
	@$(COMPOSE) -f compose/core.yml ps
	@docker ps -a --filter "label=infra.managed=true" \
		--format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

logs: ## Логи контейнера (make logs S=traefik|hello|...)
	@docker logs -f $(S)
