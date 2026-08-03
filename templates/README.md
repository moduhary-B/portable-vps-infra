# templates/

Скелеты проектов для `make project-new ARGS="<name> --kind <kind>"`.
`scripts/projects.sh new` копирует нужный шаблон в `projects/<name>/` и
подставляет плейсхолдеры:

| Плейсхолдер | Чем заменяется |
|-------------|----------------|
| `__NAME__`     | имя проекта (lowercase) |
| `__NAME_UC__`  | имя в ВЕРХНЕМ регистре (для имён env-переменных, напр. токена бота) |
| `__PORT__`     | `--port` (по умолчанию 8000) |
| `__DOMAIN__`   | `--domain` (по умолчанию `<name>.${DOMAIN}`) |

Доступные шаблоны = подкаталоги здесь: `service`, `worker`, `bot`.
Чтобы добавить свой вид — создай `templates/<kind>/` с `project.yml` +
`compose.yml` (+ Dockerfile/код) и используй те же плейсхолдеры.

Каждый `compose.yml` обязан вешать на сервис лейблы
`infra.managed=true`, `infra.project=__NAME__`, `infra.kind=<kind>` —
по ним `make snapshot` находит проекты для захвата.
