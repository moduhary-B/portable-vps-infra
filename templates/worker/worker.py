"""
Скелет фонового воркера (__NAME__). Заменяй своей логикой.
Принципы:
- бесконечный цикл с интервалом, корректный SIGTERM (docker stop);
- конфигурация из окружения, состояние в БД или /app/data (именованный том);
- идемпотентность: повторный запуск после миграции не дублирует данные.
"""
import logging
import os
import signal
import time

logging.basicConfig(
    format="%(asctime)s %(levelname)s %(name)s %(message)s", level=logging.INFO
)
log = logging.getLogger("__NAME__")

DATABASE_URL = os.environ.get("DATABASE_URL", "")
INTERVAL = int(os.environ.get("INTERVAL_SECONDS", "300"))

_running = True


def _stop(signum, frame):
    global _running
    log.info("сигнал %s — останавливаюсь", signum)
    _running = False


def tick() -> None:
    log.info("tick: работаю...")


def main() -> None:
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    log.info("__NAME__ запущен, интервал %ss", INTERVAL)
    while _running:
        try:
            tick()
        except Exception:
            log.exception("ошибка в tick")
        for _ in range(INTERVAL):
            if not _running:
                break
            time.sleep(1)
    log.info("__NAME__ остановлен")


if __name__ == "__main__":
    main()
