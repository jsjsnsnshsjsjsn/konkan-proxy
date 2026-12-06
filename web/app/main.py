"""
ApexAgent web server
====================

The split matters: **the model call happens in the browser, not here.**

The reference deployment runs where only PyPI is reachable, so a request to
generativelanguage.googleapis.com from this process dies in TLS:

    network error: TLS/SSL connection has been closed (EOF)

The browser has normal internet, so it talks to the provider directly and this
server does the two things a browser cannot:

  · run tools that need a filesystem, a subprocess, or a vault
  · keep the transcript coherent across turns

That also means the API key never reaches this process at all. It travels from
the browser to the provider, which is the strongest statement available.

    GET    /                 the app
    POST   /api/tools        execute one tool call, return its result
    GET    /api/tools/list   the tool schemas the browser hands to the model
    GET    /api/status       what this deployment can do
    POST   /api/test-key     server-side key probe (only useful with egress)
    GET    /api/models       server-side model list (only useful with egress)
    GET    /files/{name}     download a generated file
    DELETE /api/memory       forget everything remembered
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path
from typing import Any

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from pydantic import BaseModel, Field

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from core import ChatMessage, LLMConfig, Memory, tools  # noqa: E402
from core import llm  # noqa: E402

ROOT = Path(__file__).resolve().parent
app = FastAPI(title="ApexAgent", version="1.0.0", docs_url="/api/docs")

app.mount("/static", StaticFiles(directory=ROOT / "static"), name="static")
templates = Jinja2Templates(directory=ROOT / "templates")

MEMORY = Memory()


# ─────────────────────────────────────────────────────────────────── models ──


class ToolCallRequest(BaseModel):
    name: str
    arguments: dict[str, Any] = Field(default_factory=dict)
    call_id: str = "call"


class KeyTest(BaseModel):
    provider: str = "google"
    model: str = "gemini-3.8-flash"
    api_key: str = ""


# ─────────────────────────────────────────────────────────────────── routes ──


@app.get("/", response_class=HTMLResponse)
async def index(request: Request) -> HTMLResponse:
    # `request=` by keyword: the positional form resolves to the wrong overload
    # when the second argument is a dict, and raises TypeError.
    return templates.TemplateResponse(request=request, name="index.html", context={})


@app.get("/api/status")
def status() -> dict[str, Any]:
    info = tools.available()
    info.update({
        "memory": MEMORY.stats(),
        "models": {
            "google": ["gemini-3.8-flash", "gemini-3.5-flash-lite",
                       "gemini-3.6-flash", "gemini-3.1-pro-preview"],
            "anthropic": ["claude-sonnet-4-20250514", "claude-3-7-sonnet-latest"],
            "openai": ["gpt-4o", "gpt-4o-mini", "gpt-4.1"],
            "deepseek": ["deepseek-chat"],
        },
        "python": sys.version.split()[0],
        # The browser must know whether it is responsible for the model call.
        "llm_location": "browser",
    })
    return info


@app.get("/api/tools/list")
def tool_list() -> dict[str, Any]:
    """The schemas the browser sends to the provider.

    Living on the server keeps one source of truth: the schema the model sees and
    the handler that runs are declared together in core/tools.py.
    """
    return {
        "tools": tools.schemas(),
        "mutating": sorted(name for name, spec in tools.REGISTRY.items() if spec.mutating),
    }


@app.post("/api/tools")
async def run_tool(call: ToolCallRequest) -> dict[str, Any]:
    """Executes one tool and returns its result.

    The browser drives the loop, so it decides when a tool runs and whether an
    approval was granted. This endpoint trusts that decision — it is the same
    process the user is using, and a tool that could be dangerous is gated in the
    UI before the request is ever made.
    """
    config = LLMConfig(api_key="browser")   # tools that need a model use their own key
    result = await tools.run(call.name, call.call_id, call.arguments, config=config)
    return result.to_dict()


@app.post("/api/test-key")
async def test_key(body: KeyTest) -> dict[str, Any]:
    """Server-side probe. Only useful where this process has outbound network.

    The browser has its own "Test key" path which is what normally matters; this
    exists so a self-hosted deployment can tell a network problem from a key
    problem.
    """
    verdict = llm.describe_key(body.provider, body.api_key)
    if not verdict.startswith("ok"):
        return {"ok": False, "detail": verdict,
                "hint": "Open the key in AI Studio and use Copy key — the list shows a shortened value."}

    config = LLMConfig(provider=body.provider, model=body.model,
                       api_key=body.api_key.strip(), max_tokens=16)
    started = time.time()
    try:
        reply = await llm.complete(
            config=config,
            messages=[ChatMessage(role="user", content="Reply with the single word: ready")],
            tools=[],
            max_tokens=16,
        )
    except llm.LLMError as error:
        return {"ok": False, "detail": str(error),
                "hint": _hint_for(error, body.model),
                "elapsed_ms": int((time.time() - started) * 1000)}
    except Exception as error:  # noqa: BLE001
        return {"ok": False, "detail": f"{type(error).__name__}: {error}", "hint": None}

    return {
        "ok": True,
        "detail": f"replied in {int((time.time() - started) * 1000)} ms",
        "reply": (reply.text or "").strip()[:80],
        "usage": reply.usage.to_dict(),
    }


def _hint_for(error: Exception, model: str) -> str | None:
    message = str(error).lower()
    if "api key not valid" in message or "401" in message:
        return ("The key was rejected. In AI Studio the list shows a masked key — open the key "
                "and use Copy key. The full key is about 53 characters.")
    if "403" in message or "permission" in message:
        return "The key lacks permission. Check the Generative Language API is enabled for its project."
    if "404" in message or "not found" in message:
        return f"Model {model!r} was not found. Current ids look like gemini-3.8-flash."
    if "429" in message or "quota" in message:
        return "Rate limited or out of quota."
    if "tls" in message or "ssl" in message or "network" in message or "connect" in message:
        return ("This server cannot reach the provider. That is expected in a sealed sandbox — "
                "the browser makes the model call instead, so use the Test key button in Settings.")
    return None


@app.delete("/api/memory")
def forget() -> dict[str, Any]:
    return {"removed": MEMORY.forget_all()}


@app.get("/files/{name}")
def file(name: str) -> FileResponse:
    """Serves a generated file. Path traversal is prevented by resolving first."""
    vault = tools.VAULT.resolve()
    target = (vault / name).resolve()
    if vault not in target.parents and target != vault:
        raise HTTPException(status_code=400, detail="invalid filename")
    if not target.is_file():
        raise HTTPException(status_code=404, detail="no such file")
    return FileResponse(target, filename=target.name)


@app.get("/health")
def health() -> dict[str, Any]:
    return {"status": "ok", "tools": len(tools.REGISTRY), "llm": "browser"}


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
