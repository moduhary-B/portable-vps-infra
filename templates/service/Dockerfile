FROM python:3.12-slim

WORKDIR /app

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

COPY requirements.txt .
RUN pip install -r requirements.txt

COPY . .

# Каталог для данных (монтируется как именованный том)
RUN mkdir -p /app/data

EXPOSE __PORT__
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "__PORT__"]
