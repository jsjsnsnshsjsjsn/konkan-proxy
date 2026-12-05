# ─────────────────────────────────────────────────────────────────────────────
# ApexAgent execution backend
#
#   docker build -t apex-backend .
#   docker run -p 8000:8000 -e APEX_TOKEN="$(openssl rand -hex 24)" apex-backend
#
# Includes: Python 3.11, FFmpeg, Pandoc, WeasyPrint, Playwright Chromium.
# ─────────────────────────────────────────────────────────────────────────────
FROM python:3.11-slim-bookworm

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    DEBIAN_FRONTEND=noninteractive \
    PLAYWRIGHT_BROWSERS_PATH=/opt/playwright

# System dependencies.
#  · ffmpeg       → media probing / keyframes / transcoding
#  · pandoc       → DOCX/PPTX/EPUB conversion
#  · weasyprint   → Pango/Cairo stack for the PDF renderer
#  · playwright   → Chromium runtime libraries
RUN apt-get update && apt-get install -y --no-install-recommends \
        ffmpeg \
        pandoc \
        poppler-utils \
        ghostscript \
        libpango-1.0-0 \
        libpangoft2-1.0-0 \
        libcairo2 \
        libgdk-pixbuf-2.0-0 \
        libffi8 \
        shared-mime-info \
        fonts-dejavu-core \
        fonts-noto-core \
        fonts-noto-arabic \
        curl \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

# Chromium + its shared libraries (pinned in requirements.txt).
RUN playwright install --with-deps chromium \
    && rm -rf /var/lib/apt/lists/*

COPY . .

# Non-root user: code execution never runs as root.
RUN useradd --create-home --uid 10001 apex \
    && mkdir -p /tmp/apex-artifacts /tmp/apex-work \
    && chown -R apex:apex /app /tmp/apex-artifacts /tmp/apex-work /opt/playwright
USER apex

ENV PORT=8000 \
    APEX_ARTIFACT_DIR=/tmp/apex-artifacts \
    APEX_WORK_DIR=/tmp/apex-work \
    APEX_SANDBOX_MEMORY_MB=1024

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${PORT}/health" || exit 1

CMD ["uvicorn", "server:app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1", "--no-access-log"]
