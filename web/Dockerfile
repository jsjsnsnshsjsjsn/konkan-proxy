# ApexAgent web
#
#   docker build -t apexagent-web .
#   docker run -p 8080:8080 -v apex_vault:/data/vault apexagent-web
#
# The vault is a volume on purpose: generated files must survive a redeploy.

FROM python:3.12-slim AS base

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /srv

# curl is here for the healthcheck; nothing else needs a compiler because every
# dependency ships a wheel.
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY core ./core
COPY app ./app

# Non-root, with a writable home for the SQLite memory file.
RUN useradd --create-home --uid 10001 apex \
 && mkdir -p /data/vault /data/state \
 && chown -R apex:apex /data /srv
USER apex

ENV APEX_VAULT=/data/vault \
    APEX_MEMORY_DB=/data/state/memory.sqlite3 \
    APEX_HOST=0.0.0.0 \
    APEX_PORT=8080

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=4s --start-period=10s --retries=3 \
  CMD curl -fsS http://127.0.0.1:8080/health || exit 1

WORKDIR /srv/app
CMD ["python", "-m", "uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8080"]
