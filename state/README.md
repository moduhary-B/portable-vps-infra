# state/

`running.yml` здесь генерируется командой `make snapshot` и описывает
**желаемое состояние** сервера — какие проекты должны быть подняты на
новом сервере после миграции.

Формат (пример):

```yaml
generated_at: "2026-06-06 12:00:00 MSK"
registry_host: "localhost:5000"
projects:
  - name: opencode
    image: localhost:5000/opencode:latest
    capture: image            # image | commit
    restart_policy: unless-stopped
    was_running: true         # поднимать ли на новом сервере
    volumes: [opencode_data]  # именованные тома (выгружаются в _volumes/*.tar)
```

`make bootstrap` читает копию этого файла из восстановленного
`${DATA_ROOT}/_state/running.yml` (она едет в restic-бэкапе) и поднимает
ровно те проекты, у которых `was_running: true`.

> Не редактируй `running.yml` руками — он перезаписывается каждым снапшотом.
