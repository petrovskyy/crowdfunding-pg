FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

RUN pip install --no-cache-dir \
    "psycopg[binary]==3.2.3" \
    "boto3==1.35.50" \
    "awscli==1.35.16"

WORKDIR /app
COPY collector.py /app/collector.py

# SIGTERM-clean exit; the run script issues `docker compose stop collector`.
STOPSIGNAL SIGTERM

ENTRYPOINT ["python", "/app/collector.py"]
