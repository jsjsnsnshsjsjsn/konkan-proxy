"""
ApexAgent web server
====================

One FastAPI process that serves the UI and streams the agent's events.

    GET  /                    the app
    GET  /api/status          what this deployment can do
    POST /api/chat            start a turn; returns Server-Sent Events
    POST /api/approve         {id, approved} — resolves a paused tool
    POST /api/cancel          stop the current run
    GET  /files/{name}        download or preview a generated file
    DELETE /api/memory        forget everything remembered

Why SSE rather than WebSockets: the stream is one-directional (server → browser)
and the two things the browser sends back — an approval and a cancellation — are
naturally separate requests. SSE reconnects on its own and survives proxies that
break WebSockets, which matters for a self-hosted deployment behind Caddy.

Credentials never reach the server's disk. The browser holds the API key and
sends it with each turn; nothing is logged.
"""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
from typing import Any, AsyncIterator

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from pydantic import BaseModel, Field

import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from core import AgentEngine, LLMConfig, Memory, tools  # noqa: E402
from core import events as event_types  # noqa: E402

ROOT = Path(__file__).resolve().parent
app = FastAPI(title="ApexAgent", version="1.0.0", docs_url="/api/docs")

app.mount("/static", StaticFiles(directory=ROOT / "static"), name="static")
templates = Jinja2Templates(directory=ROOT / "templates")

MEMORY = Memory()
ENGINE = AgentEngine(memory=MEMORY)
RUN_LOCK = asyncio.Lock()


# ─────────────────────────────────────────────────────────────────── models ──


class ChatRequest(BaseModel):
    prompt: str = Field(min_length=1, max_length=32_000)
    provider: str = "openai"
    model: str = "gpt-4o-mini"
    api_key: str = ""
    base_url: str = ""
    temperature: float = 0.2
    auto_approve: bool = False


class ApprovalAnswer(BaseModel):
    id: str
    approved: bool


# ─────────────────────────────────────────────────────────────────── routes ──


@app.get("/", response_class=HTMLResponse)
async def index(request: Request) -> HTMLResponse:
    # `request=` first: the positional form is deprecated and, with a dict as
    # the second argument, resolves to the wrong overload and raises.
    return templates.TemplateResponse(request=request, name="index.html", context={})


@app.get("/api/status")
def status() -> dict[str, Any]:
    info = tools.available()
    info.update({
        "memory": MEMORY.stats(),
        "models": {
            "openai": ["gpt-4o", "gpt-4o-mini", "gpt-4.1", "o4-mini"],
            "anthropic": ["claude-sonnet-4-20250514", "claude-3-7-sonnet-latest",
                          "claude-3-5-haiku-latest"],
            "google": ["gemini-2.0-flash", "gemini-2.5-pro"],
            "deepseek": ["deepseek-chat"],
        },
        "python": sys.version.split()[0],
    })
    return info


@app.post("/api/chat")
async def chat(request: ChatRequest) -> StreamingResponse:
    """Starts a turn. Everything the browser needs arrives as SSE."""
    config = LLMConfig(
        provider=request.provider,
        model=request.model,
        api_key=request.api_key.strip(),
        base_url=request.base_url.strip(),
        temperature=max(0.0, min(request.temperature, 2.0)),
    )

    async def stream() -> AsyncIterator[bytes]:
        # One run at a time: two concurrent turns would interleave approvals and
        # make the transcript incoherent.
        if RUN_LOCK.locked():
            yield event_types.Event(
                event_types.EventKind.ERROR,
                {"message": "A run is already in progress. Cancel it or wait."},
            ).to_sse().encode()
            return

        async with RUN_LOCK:
            try:
                async for event in ENGINE.run(
                    request.prompt,
                    config=config,
                    auto_approve=request.auto_approve,
                ):
                    yield event.to_sse().encode()
                    # Flush points: the browser should see a tool start before
                    # the tool finishes, even when the tool takes a minute.
                    await asyncio.sleep(0)
            except asyncio.CancelledError:
                # The client hung up; release the lock and stop cleanly.
                ENGINE.cancel()
                raise
            except Exception as error:  # noqa: BLE001
                yield event_types.Event(
                    event_types.EventKind.ERROR,
                    {"message": f"{type(error).__name__}: {error}"},
                ).to_sse().encode()

    return StreamingResponse(
        stream(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache, no-transform",
            "X-Accel-Buffering": "no",   # nginx and Caddy must not buffer the stream
            "Connection": "keep-alive",
        },
    )


@app.post("/api/approve")
def approve(answer: ApprovalAnswer) -> dict[str, Any]:
    accepted = ENGINE.resolve_approval(answer.id, answer.approved)
    if not accepted:
        raise HTTPException(status_code=409, detail="That approval is no longer waiting.")
    return {"ok": True, "approved": answer.approved}


@app.post("/api/cancel")
def cancel() -> dict[str, Any]:
    ENGINE.cancel()
    return {"ok": True}


@app.post("/api/reset")
def reset() -> dict[str, Any]:
    ENGINE.reset()
    return {"ok": True}


@app.delete("/api/memory")
def forget() -> dict[str, Any]:
    return {"removed": MEMORY.forget_all()}


@app.get("/files/{name}")
def file(name: str) -> FileResponse:
    """Serves a generated file. Names are sanitised by the tool layer, and the
    path is resolved and re-checked so `..` cannot escape the vault."""
    vault = tools.VAULT.resolve()
    target = (vault / name).resolve()
    if vault not in target.parents and target != vault:
        raise HTTPException(status_code=400, detail="invalid filename")
    if not target.is_file():
        raise HTTPException(status_code=404, detail="no such file")
    return FileResponse(target, filename=target.name)


@app.get("/health")
def health() -> dict[str, Any]:
    return {"status": "ok", "tools": len(tools.REGISTRY)}


def main() -> None:
    import uvicorn

    uvicorn.run(
        "main:app",
        host=os.getenv("APEX_HOST", "0.0.0.0"),
        port=int(os.getenv("APEX_PORT", "8080")),
        reload=os.getenv("APEX_RELOAD") == "1",
    )


if __name__ == "__main__":
    main()
