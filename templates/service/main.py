"""
Скелет веб-сервиса (__NAME__). Заменяй своим кодом.
Принципы переносимости:
- конфигурация ТОЛЬКО из окружения (никаких хардкодов IP/доменов/секретов);
- к другим сервисам — по docker-имени (postgres:5432);
- файлы пишем только в /app/data (именованный том -> попадает в snapshot).
"""
import os

from fastapi import FastAPI

app = FastAPI(title="__NAME__")

DATABASE_URL = os.environ.get("DATABASE_URL", "")


@app.get("/")
def root():
    return {"service": "__NAME__", "status": "ok"}


@app.get("/health")
def health():
    return {"status": "healthy", "db_configured": bool(DATABASE_URL)}
