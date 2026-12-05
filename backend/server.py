"""
ApexAgent execution backend
===========================

One FastAPI service that exposes every agent tool over a single authenticated
URL, so ApexAgent can run entirely on your own infrastructure instead of
third-party APIs.

Endpoints
─────────
  GET  /health                          liveness + which capabilities are present
  POST /tools/search                    Tavily → Serper → DuckDuckGo fallback
  POST /tools/fetch                     readable markdown extraction (JS-capable)
  POST /tools/sandbox/execute           Python / Node / Bash in a locked-down subprocess
  POST /tools/browser/run               Playwright scripted navigation + screenshot
  POST /tools/documents/extract         PDF / DOCX / PPTX / XLSX / CSV / HTML → text
  POST /tools/documents/pdf             Markdown → styled PDF (WeasyPrint)
  POST /tools/media/probe               ffprobe + keyframes + optional Whisper
  GET  /artifacts/{name}                files produced by the sandbox

Auth
────
Send `Authorization: Bearer $APEX_TOKEN`. If `APEX_TOKEN` is unset the server
runs in open mode *only* when `APEX_ALLOW_INSECURE=1`; otherwise it refuses to
start, because an open code-execution endpoint on the public internet is a
hostile act against yourself.

Run locally
───────────
  pip install -r requirements.txt && uvicorn server:app --host 0.0.0.0 --port 8000

Docker
──────
  docker build -t apex-backend . && docker run -p 8000:8000 \\
      -e APEX_TOKEN=$(openssl rand -hex 24) apex-backend
"""

from __future__ import annotations

import base64
import json
import logging
import os
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path
from typing import Any, Literal

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, Response
from pydantic import BaseModel, Field

# Optional dependencies are imported lazily so the service boots even with a
# trimmed image; each feature reports its own availability in /health.
LOG = logging.getLogger("apex")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

VERSION = "1.0.0"
ARTIFACT_DIR = Path(os.getenv("APEX_ARTIFACT_DIR", "/tmp/apex-artifacts"))
WORK_DIR = Path(os.getenv("APEX_WORK_DIR", "/tmp/apex-work"))
TOKEN = os.getenv("APEX_TOKEN", "").strip()
ALLOW_INSECURE = os.getenv("APEX_ALLOW_INSECURE") == "1"
MAX_UPLOAD_BYTES = int(os.getenv("APEX_MAX_UPLOAD_MB", "2048")) * 1024 * 1024

ARTIFACT_DIR.mkdir(parents=True, exist_ok=True)
WORK_DIR.mkdir(parents=True, exist_ok=True)

if not TOKEN and not ALLOW_INSECURE:
    LOG.error(
        "APEX_TOKEN is not set. Refusing to run an unauthenticated code-execution "
        "service. Set APEX_TOKEN, or APEX_ALLOW_INSECURE=1 for a local-only instance."
    )
    sys.exit(1)


# ─────────────────────────────────────────────────────────────── app skeleton ──

app = FastAPI(
    title="ApexAgent Backend",
    version=VERSION,
    description="Self-hosted execution engine for the ApexAgent iOS app.",
)
app.add_middleware(
    CORSMiddleware,
    allow_origins=os.getenv("APEX_CORS_ORIGINS", "*").split(","),
    allow_methods=["*"],
    allow_headers=["*"],
)


async def require_token(authorization: str | None = Header(default=None)) -> None:
    if not TOKEN:
        return  # explicit insecure local mode
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Missing bearer token")
    if authorization.split(" ", 1)[1].strip() != TOKEN:
        raise HTTPException(status_code=401, detail="Invalid bearer token")


def capability(name: str, probe: str) -> bool:
    return shutil.which(probe) is not None


def python_module(name: str) -> bool:
    try:
        __import__(name)
        return True
    except Exception:  # noqa: BLE001
        return False


# ────────────────────────────────────────────────────────────────────── models ──


class SearchRequest(BaseModel):
    query: str
    depth: Literal["quick", "standard", "advanced"] = "standard"
    max_results: int = Field(default=8, ge=1, le=20)


class FetchRequest(BaseModel):
    url: str
    render_js: bool = False


class ExecuteRequest(BaseModel):
    code: str
    language: Literal["python", "node", "bash"] = "python"
    timeout: int = Field(default=60, ge=1, le=300)
    files: list[str] = Field(default_factory=list)
    allow_network: bool = False


class BrowserAction(BaseModel):
    type: str
    selector: str | None = None
    text: str | None = None
    url: str | None = None
    amount: int | None = None


class BrowserRequest(BaseModel):
    actions: list[BrowserAction] = Field(default_factory=list)
    session_id: str = ""
    viewport: dict[str, int] = Field(default_factory=lambda: {"width": 1280, "height": 900})


class PDFRequest(BaseModel):
    markdown: str
    title: str = "ApexAgent document"
    theme: Literal["luxury", "minimal", "technical", "report"] = "luxury"


# ─────────────────────────────────────────────────────────────────────── health ──


@app.get("/health")
def health() -> dict[str, Any]:
    tools = ["search", "fetch", "sandbox", "documents", "media"]
    if capability("node", "node") or capability("node", "nodejs"):
        pass
    if python_module("playwright"):
        tools.append("browser")
    return {
        "status": "ok",
        "version": VERSION,
        "tools": tools,
        "ffmpeg": capability("ffmpeg", "ffmpeg"),
        "ffprobe": capability("ffprobe", "ffprobe"),
        "playwright": python_module("playwright"),
        "pandoc": capability("pandoc", "pandoc"),
        "weasyprint": python_module("weasyprint") or capability("weasyprint", "weasyprint"),
        "whisper": python_module("faster_whisper") or capability("whisper", "whisper"),
        "tavily": bool(os.getenv("TAVILY_API_KEY")),
        "serper": bool(os.getenv("SERPER_API_KEY")),
        "auth": "bearer" if TOKEN else "insecure",
    }


# ────────────────────────────────────────────────────────────────────── search ──


@app.post("/tools/search", dependencies=[Depends(require_token)])
def search(request: SearchRequest) -> dict[str, Any]:
    """Tavily → Serper → DuckDuckGo, returning extracted content."""
    from tools import search as search_tools

    started = time.time()
    result = search_tools.search(
        query=request.query,
        depth=request.depth,
        max_results=request.max_results,
    )
    result["elapsed_ms"] = int((time.time() - started) * 1000)
    return result


@app.post("/tools/fetch", dependencies=[Depends(require_token)])
def fetch(request: FetchRequest) -> dict[str, Any]:
    from tools import search as search_tools

    return search_tools.fetch(url=request.url, render_js=request.render_js)


# ───────────────────────────────────────────────────────────────────── sandbox ──


@app.post("/tools/sandbox/execute", dependencies=[Depends(require_token)])
def execute(request: ExecuteRequest) -> dict[str, Any]:
    """Runs code in a locked-down subprocess with CPU/memory/time limits."""
    from tools import sandbox

    job_id = uuid.uuid4().hex[:12]
    return sandbox.execute(
        code=request.code,
        language=request.language,
        timeout=request.timeout,
        job_id=job_id,
        allow_network=request.allow_network,
    )


@app.get("/artifacts/{name}", dependencies=[Depends(require_token)])
def artifact(name: str) -> Response:
    # Path traversal guard: only allow a flat filename inside the artifact dir.
    if "/" in name or "\\" in name or name.startswith("."):
        raise HTTPException(status_code=400, detail="Invalid artifact name")
    path = ARTIFACT_DIR / name
    if not path.is_file():
        raise HTTPException(status_code=404, detail="Artifact not found")
    return FileResponse(path, filename=name)


# ───────────────────────────────────────────────────────────────────── browser ──


@app.post("/tools/browser/run", dependencies=[Depends(require_token)])
def browser(request: BrowserRequest) -> dict[str, Any]:
    from tools import browser as browser_tools

    try:
        return browser_tools.run(
            actions=[action.model_dump() for action in request.actions],
            session_id=request.session_id,
            viewport=request.viewport,
        )
    except Exception as error:  # noqa: BLE001
        LOG.exception("browser run failed")
        return {"ok": False, "error": str(error), "url": "", "title": "", "text": ""}


# ─────────────────────────────────────────────────────────────────── documents ──


@app.post("/tools/documents/extract", dependencies=[Depends(require_token)])
async def extract_document(file: UploadFile = File(...)) -> dict[str, Any]:
    from tools import documents

    data = await file.read()
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(status_code=413, detail="File exceeds the configured upload limit")

    suffix = Path(file.filename or "upload.bin").suffix.lower()
    with tempfile.NamedTemporaryFile(suffix=suffix, dir=WORK_DIR, delete=False) as handle:
        handle.write(data)
        temp_path = Path(handle.name)

    try:
        return documents.extract(path=temp_path, filename=file.filename or "upload")
    finally:
        temp_path.unlink(missing_ok=True)


@app.post("/tools/documents/pdf", dependencies=[Depends(require_token)])
def render_pdf(request: PDFRequest) -> Response:
    from tools import documents

    pdf_bytes = documents.render_pdf(
        markdown=request.markdown, title=request.title, theme=request.theme
    )
    if not pdf_bytes:
        raise HTTPException(status_code=500, detail="PDF rendering failed")
    return Response(
        content=pdf_bytes,
        media_type="application/pdf",
        headers={"Content-Disposition": 'inline; filename="document.pdf"'},
    )


# ─────────────────────────────────────────────────────────────────────── media ──


@app.post("/tools/media/probe", dependencies=[Depends(require_token)])
async def probe_media(
    file: UploadFile = File(...),
    frames: int = Form(8),
    transcribe: bool = Form(False),
) -> dict[str, Any]:
    from tools import media

    suffix = Path(file.filename or "media.mp4").suffix.lower()
    with tempfile.NamedTemporaryFile(suffix=suffix, dir=WORK_DIR, delete=False) as handle:
        while chunk := await file.read(4 * 1024 * 1024):
            handle.write(chunk)
        temp_path = Path(handle.name)

    try:
        return media.probe(path=temp_path, frames=max(1, min(frames, 24)), transcribe=transcribe)
    finally:
        temp_path.unlink(missing_ok=True)


# ─────────────────────────────────────────────────────────────── error surface ──


@app.exception_handler(Exception)
async def unhandled(request, error: Exception):  # noqa: ANN001, ARG001
    LOG.exception("unhandled error on %s", request.url.path)
    return JSONResponse(status_code=500, content={"error": str(error)})


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(
        "server:app",
        host="0.0.0.0",
        port=int(os.getenv("PORT", "8000")),
        log_level="info",
    )
