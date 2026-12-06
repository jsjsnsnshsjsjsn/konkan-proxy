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

import time  # noqa: E402

from core import AgentEngine, ChatMessage, LLMConfig, Memory, tools  # noqa: E402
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
            "google": ["gemini-3.8-flash", "gemini-3.5-flash-lite",
                       "gemini-3.6-flash", "gemini-3.1-pro-preview"],
            "deepseek": ["deepseek-chat"],
        },
        "python": sys.version.split()[0],
    })
    return info


class KeyTest(BaseModel):
    provider: str = "google"
    model: str = "gemini-3.8-flash"
    api_key: str = ""


@app.post("/api/test-key")
async def test_key(body: KeyTest) -> dict[str, Any]:
    """Sends one tiny request to the provider and reports exactly what happened.

    This exists because the alternative — a chat turn that fails with a generic
    message — tells you nothing about *why*. A wrong model name, a masked key
    and a billing problem all look identical from the compose box.
    """
    from core import llm

    # `describe_key` returns prose starting with "ok" when the shape is
    # plausible — anything else is a defect in the key as pasted, and there is no
    # point spending a network round-trip to discover it.
    verdict = llm.describe_key(body.provider, body.api_key)
    if not verdict.startswith("ok"):
        return {
            "ok": False,
            "detail": verdict,
            "hint": "Open the key in AI Studio and use Copy key — the list shows a shortened value.",
        }

    config = LLMConfig(
        provider=body.provider, model=body.model, api_key=body.api_key.strip(), max_tokens=16
    )
    started = time.time()
    try:
        reply = await llm.complete(
            config=config,
            messages=[ChatMessage(role="user", content="Reply with the single word: ready")],
            tools=[],
            max_tokens=16,
        )
    except llm.LLMError as error:
        return {
            "ok": False,
            "detail": str(error),
            "hint": _hint_for(error, body.provider, body.model),
            "elapsed_ms": int((time.time() - started) * 1000),
        }
    except Exception as error:  # noqa: BLE001
        return {"ok": False, "detail": f"{type(error).__name__}: {error}", "hint": None}

    return {
        "ok": True,
        "detail": f"replied in {int((time.time() - started) * 1000)} ms",
        "model": llm._gemini_model(body.model) if body.provider in {"google", "gemini"} else body.model,
        "reply": (reply.text or "").strip()[:80],
        "usage": reply.usage.to_dict(),
    }


def _hint_for(error: Exception, provider: str, model: str) -> str | None:
    """Turns a provider error into the one sentence that usually fixes it."""
    message = str(error).lower()
    if "api key not valid" in message or "api_key_invalid" in message or "401" in message:
        return ("The key was rejected. In AI Studio the list shows a masked key — open the key "
                "detail and use Copy key. The full key is about 53 characters.")
    if "403" in message or "permission" in message or "not enabled" in message:
        return ("The key lacks permission for this API. Check that the Generative Language API "
                "is enabled for the key's project, and that the key is not restricted to a "
                "different API.")
    if "404" in message or "not found" in message or "is not supported" in message:
        return (f"Model {model!r} was not found. Current ids look like gemini-3.8-flash, "
                f"gemini-3.5-flash-lite, gemini-3.1-pro-preview.")
    if "429" in message or "quota" in message or "rate" in message:
        return "Rate limited or out of quota. Wait a minute, or check the plan for this project."
    if "tls" in message or "ssl" in message or "network" in message or "connect" in message:
        return ("The server could not reach the provider. If you are self-hosting, check that "
                "the container has outbound network access.")
    if "400" in message:
        return "The provider rejected the request shape — this is a bug in ApexAgent, not your key."
    return None


@app.get("/api/models")
async def list_models(provider: str = "google", api_key: str = "") -> dict[str, Any]:
    """Asks the provider which models this key can actually use.

    Hard-coded model lists rot — Gemini alone has renamed and retired a dozen ids
    in a year. Querying is the only list that stays true.
    """
    import httpx

    if not api_key:
        return {"ok": False, "detail": "no key", "models": []}

    try:
        async with httpx.AsyncClient(timeout=20.0) as client:
            if provider in {"google", "gemini"}:
                response = await client.get(
                    "https://generativelanguage.googleapis.com/v1beta/models",
                    headers={"x-goog-api-key": api_key, "Authorization": f"Bearer {api_key}"},
                    params={"pageSize": 200},
                )
                payload = response.json()
                names = [
                    entry["name"].split("/")[-1]
                    for entry in payload.get("models", [])
                    if "generateContent" in (entry.get("supportedGenerationMethods") or [])
                ]
            elif provider == "anthropic":
                response = await client.get(
                    "https://api.anthropic.com/v1/models",
                    headers={"x-api-key": api_key, "anthropic-version": "2023-06-01"},
                )
                names = [entry["id"] for entry in response.json().get("data", [])]
            else:
                response = await client.get(
                    "https://api.openai.com/v1/models",
                    headers={"Authorization": f"Bearer {api_key}"},
                )
                names = sorted(
                    entry["id"] for entry in response.json().get("data", [])
                    if entry.get("id")
                )

        if response.status_code != 200:
            return {"ok": False, "detail": f"HTTP {response.status_code}: {response.text[:200]}",
                    "models": []}
        return {"ok": True, "models": sorted(set(names)), "detail": f"{len(set(names))} models"}

    except Exception as error:  # noqa: BLE001
        return {"ok": False, "detail": f"{type(error).__name__}: {error}", "models": []}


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
