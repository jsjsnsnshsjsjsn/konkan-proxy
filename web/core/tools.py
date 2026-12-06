"""
Tool surface
============

Every capability the model may call, described in one place so the schema it
sees and the function that runs can never disagree.

Two rules the whole file obeys:

  · **Failures are values.** A tool returns `ToolResult`. Raising would abort
    the loop and throw away the plan; returning lets the model read the error
    and correct itself, which is the point of ReAct.
  · **Files land in one vault.** Anything produced becomes a `FileArtifact`
    served by `/files/{name}`, so the UI can show it without knowing which tool
    made it.

The backend tools (search, sandbox, browser, documents) are *optional*. When
`backend/` is deployed they are used; when it is not, the tool reports exactly
what is missing instead of pretending to work.
"""

from __future__ import annotations

import asyncio
import csv
import io
import json
import os
import re
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Awaitable, Callable

import httpx

from .types import FileArtifact, LLMConfig, ToolResult

VAULT = Path(os.getenv("APEX_VAULT", Path.home() / ".apexagent" / "vault"))
BACKEND_URL = os.getenv("APEX_BACKEND_URL", "").rstrip("/")
BACKEND_TOKEN = os.getenv("APEX_BACKEND_TOKEN", "")
APEX_TOKEN = os.getenv("APEX_TOKEN", "")

# Hard ceilings. They exist so a runaway model cannot fill the disk or the
# metered API budget in one turn.
MAX_FETCH_CHARS = 60_000
MAX_TOOL_CHARS = 40_000


# ─────────────────────────────────────────────────────────────── registration ──


@dataclass(slots=True)
class ToolSpec:
    name: str
    description: str
    parameters: dict[str, Any]
    handler: Callable[..., Awaitable[ToolResult]]
    # Tools that touch the outside world can be gated behind approval.
    mutating: bool = False
    risk: str = "low"


REGISTRY: dict[str, ToolSpec] = {}


def tool(
    *,
    name: str,
    description: str,
    parameters: dict[str, Any],
    mutating: bool = False,
    risk: str = "low",
) -> Callable[[Callable[..., Awaitable[ToolResult]]], Callable[..., Awaitable[ToolResult]]]:
    def register(handler: Callable[..., Awaitable[ToolResult]]) -> Callable[..., Awaitable[ToolResult]]:
        REGISTRY[name] = ToolSpec(
            name=name,
            description=description,
            parameters=parameters,
            handler=handler,
            mutating=mutating,
            risk=risk,
        )
        return handler

    return register


def schemas() -> list[dict[str, Any]]:
    """The tool list handed to the model each step."""
    return [
        {"name": spec.name, "description": spec.description, "parameters": spec.parameters}
        for spec in REGISTRY.values()
    ]


async def run(name: str, call_id: str, arguments: dict[str, Any], *, config: LLMConfig) -> ToolResult:
    """Executes one tool, converting every failure into a result."""
    spec = REGISTRY.get(name)
    if spec is None:
        known = ", ".join(sorted(REGISTRY))
        return ToolResult.failure(call_id, name, f"Unknown tool {name!r}. Available: {known}")

    started = time.time()
    try:
        result = await asyncio.wait_for(
            spec.handler(call_id=call_id, arguments=arguments, config=config),
            timeout=180.0,
        )
    except asyncio.TimeoutError:
        return ToolResult.failure(call_id, name, "the tool exceeded its 180s budget")
    except TypeError as error:
        return ToolResult.failure(call_id, name, f"bad arguments: {error}")
    except Exception as error:  # noqa: BLE001 — one tool must not kill the run
        return ToolResult.failure(call_id, name, f"{type(error).__name__}: {error}")

    result.duration_ms = int((time.time() - started) * 1000)
    if len(result.content) > MAX_TOOL_CHARS:
        result.content = result.content[:MAX_TOOL_CHARS] + "\n…[truncated]"
    return result


def describe_call(name: str, arguments: dict[str, Any]) -> tuple[str, str, str]:
    """Human-readable summary for the approval card: (summary, detail, risk)."""
    spec = REGISTRY.get(name)
    risk = spec.risk if spec else "medium"
    pretty = json.dumps(arguments, ensure_ascii=False, indent=2)
    if len(pretty) > 1200:
        pretty = pretty[:1200] + "\n…"
    summary = {
        "browse": "Open a website and interact with it",
        "create_file": "Create a file",
        "run_python": "Run code",
        "github_push": "Push code to GitHub",
    }.get(name, f"Run {name}")
    return summary, pretty, risk


# ─────────────────────────────────────────────────────────────────── helpers ──


def _vault() -> Path:
    VAULT.mkdir(parents=True, exist_ok=True)
    return VAULT


def _safe_name(name: str) -> str:
    stem = re.sub(r"[^A-Za-z0-9._-]+", "-", Path(name).name).strip("-") or "file"
    return stem[:120]


def _artifact(path: Path, mime: str = "application/octet-stream") -> FileArtifact:
    return FileArtifact(
        name=path.name,
        path=str(path),
        mime=mime,
        size_bytes=path.stat().st_size if path.exists() else 0,
    )


async def _backend(path: str, payload: dict[str, Any]) -> dict[str, Any]:
    """Calls the optional self-hosted execution backend."""
    if not BACKEND_URL:
        raise RuntimeError(
            "no execution backend configured. Set APEX_BACKEND_URL and "
            "APEX_BACKEND_TOKEN, or deploy backend/ (see docs/WEB.md)."
        )
    headers = {"Content-Type": "application/json"}
    if BACKEND_TOKEN:
        headers["Authorization"] = f"Bearer {BACKEND_TOKEN}"
    async with httpx.AsyncClient(timeout=180.0) as client:
        response = await client.post(f"{BACKEND_URL}{path}", json=payload, headers=headers)
    if response.status_code != 200:
        raise RuntimeError(f"backend returned HTTP {response.status_code}: {response.text[:300]}")
    return response.json()


# ────────────────────────────────────────────────────────────────── web_search ──


@tool(
    name="web_search",
    description=(
        "Search the live web and return extracted page content with source URLs. "
        "Use this for anything current, factual, or beyond your training data. "
        "Always cite the URLs you used in your final answer."
    ),
    parameters={
        "type": "object",
        "properties": {
            "query": {"type": "string", "description": "Search query, in the user's language."},
            "depth": {
                "type": "string",
                "enum": ["quick", "standard", "deep"],
                "description": "quick=1 source, standard=5, deep=10 with full text.",
            },
        },
        "required": ["query"],
    },
)
async def web_search(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    query = str(arguments.get("query", "")).strip()
    if not query:
        return ToolResult.failure(call_id, "web_search", "query is required")

    depth = arguments.get("depth", "standard")
    results: list[dict[str, Any]] = []

    try:
        body = await _backend(
            "/tools/search",
            {"query": query, "depth": depth, "max_results": {"quick": 3, "standard": 6, "deep": 12}.get(depth, 6)},
        )
        results = body.get("results") or []
    except Exception:  # noqa: BLE001 — fall back to a keyless search
        results = await _duckduckgo(query)

    if not results:
        return ToolResult(
            call_id=call_id,
            name="web_search",
            ok=False,
            content=f"No results for {query!r}. Try different wording, or say so plainly.",
            error="no results",
        )

    lines = [f"Search results for {query!r}:\n"]
    for index, item in enumerate(results, start=1):
        title = item.get("title") or item.get("url", "")
        url = item.get("url", "")
        snippet = (item.get("content") or item.get("snippet") or "").strip()
        lines.append(f"{index}. {title}\n   {url}\n   {snippet[:900]}\n")
    return ToolResult(call_id=call_id, name="web_search", ok=True, content="\n".join(lines))


async def _duckduckgo(query: str) -> list[dict[str, Any]]:
    """Keyless fallback, so search works before any key is entered."""
    try:
        async with httpx.AsyncClient(timeout=20.0, follow_redirects=True) as client:
            response = await client.get(
                "https://api.duckduckgo.com/",
                params={"q": query, "format": "json", "no_html": 1, "skip_disambig": 1},
                headers={"User-Agent": "ApexAgent/1.0"},
            )
            data = response.json()
    except Exception:  # noqa: BLE001
        return []

    found: list[dict[str, Any]] = []
    if data.get("AbstractText"):
        found.append({
            "title": data.get("Heading") or query,
            "url": data.get("AbstractURL", ""),
            "content": data["AbstractText"],
        })
    for topic in data.get("RelatedTopics") or []:
        if isinstance(topic, dict) and topic.get("Text"):
            found.append({
                "title": topic["Text"][:100],
                "url": topic.get("FirstURL", ""),
                "content": topic["Text"],
            })
        if len(found) >= 8:
            break
    return found


# ───────────────────────────────────────────────────────────────────── fetch_url ──


@tool(
    name="fetch_url",
    description="Fetch one page and return it as readable markdown. Use after web_search to read a source in full.",
    parameters={
        "type": "object",
        "properties": {"url": {"type": "string", "description": "Absolute http(s) URL."}},
        "required": ["url"],
    },
)
async def fetch_url(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    url = str(arguments.get("url", "")).strip()
    if not url.startswith(("http://", "https://")):
        return ToolResult.failure(call_id, "fetch_url", "url must start with http:// or https://")

    try:
        body = await _backend("/tools/fetch", {"url": url, "max_chars": MAX_FETCH_CHARS})
        text = body.get("markdown") or body.get("content") or ""
    except Exception:  # noqa: BLE001
        try:
            async with httpx.AsyncClient(timeout=30.0, follow_redirects=True) as client:
                response = await client.get(url, headers={"User-Agent": "ApexAgent/1.0"})
            text = _readable(response.text)
        except Exception as error:  # noqa: BLE001
            return ToolResult.failure(call_id, "fetch_url", f"could not fetch {url}: {error}")

    if not text.strip():
        return ToolResult.failure(call_id, "fetch_url", f"{url} returned no readable text")
    return ToolResult(call_id=call_id, name="fetch_url", ok=True,
                      content=f"# {url}\n\n{text[:MAX_FETCH_CHARS]}")


def _readable(html: str) -> str:
    """Crude but honest HTML→text: drops script/style, keeps structure."""
    import html as html_lib

    html = re.sub(r"(?is)<(script|style|noscript|svg)[^>]*>.*?</\1>", " ", html)
    html = re.sub(r"(?is)<br\s*/?>", "\n", html)
    html = re.sub(r"(?is)</(p|div|li|h[1-6]|tr)>", "\n", html)
    html = re.sub(r"(?is)<li[^>]*>", "• ", html)
    html = re.sub(r"(?is)<[^>]+>", " ", html)
    text = html_lib.unescape(html)
    text = re.sub(r"[ \t\u00a0]+", " ", text)
    text = re.sub(r"\n\s*\n\s*\n+", "\n\n", text)
    return text.strip()


# ──────────────────────────────────────────────────────────────── run_python ──


@tool(
    name="run_python",
    description=(
        "Execute real Python in a sandbox and return stdout, stderr, exit code and any "
        "files it wrote. Use it for calculations, data analysis, charts, and anything "
        "that must actually run. Never guess a result you can compute."
    ),
    parameters={
        "type": "object",
        "properties": {
            "code": {"type": "string", "description": "Complete Python source. Print what you want to see."},
            "language": {"type": "string", "enum": ["python", "node", "bash"], "description": "Default python."},
        },
        "required": ["code"],
    },
    risk="medium",
)
async def run_python(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    code = str(arguments.get("code", ""))
    if not code.strip():
        return ToolResult.failure(call_id, "run_python", "code is required")

    try:
        body = await _backend("/tools/sandbox/execute", {
            "code": code,
            "language": arguments.get("language", "python"),
            "timeout": 120,
        })
    except Exception as error:  # noqa: BLE001
        return ToolResult.failure(call_id, "run_python", str(error))

    artifacts: list[FileArtifact] = []
    for produced in body.get("files") or []:
        name = _safe_name(produced.get("name", "output"))
        content = produced.get("content_base64") or produced.get("content")
        if not content:
            continue
        target = _vault() / name
        if produced.get("content_base64"):
            import base64

            target.write_bytes(base64.b64decode(content))
        else:
            target.write_text(str(content), encoding="utf-8")
        artifacts.append(_artifact(target))

    stdout = (body.get("stdout") or "").strip()
    stderr = (body.get("stderr") or "").strip()
    exit_code = body.get("exit_code", 0)

    report = [f"exit code: {exit_code}"]
    if stdout:
        report.append(f"stdout:\n{stdout}")
    if stderr:
        report.append(f"stderr:\n{stderr}")
    if artifacts:
        report.append("files written: " + ", ".join(a.name for a in artifacts))

    return ToolResult(
        call_id=call_id,
        name="run_python",
        ok=exit_code == 0,
        content="\n\n".join(report),
        artifacts=artifacts,
        error=None if exit_code == 0 else stderr[:400] or "non-zero exit",
    )


# ─────────────────────────────────────────────────────────────────── browse ──


@tool(
    name="browse",
    description=(
        "Drive a real headless browser: open a page, click, type, scroll, and read "
        "the rendered text. Use it when a page needs JavaScript or a form, and when "
        "web_search is not enough. Actions run in order."
    ),
    parameters={
        "type": "object",
        "properties": {
            "url": {"type": "string", "description": "Page to open."},
            "actions": {
                "type": "array",
                "description": "Ordered steps: {type: click|type|scroll|wait|extract, selector?, text?}",
                "items": {"type": "object"},
            },
        },
        "required": ["url"],
    },
    mutating=True,
    risk="high",
)
async def browse(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    url = str(arguments.get("url", "")).strip()
    if not url.startswith(("http://", "https://")):
        return ToolResult.failure(call_id, "browse", "url must start with http:// or https://")

    try:
        body = await _backend("/tools/browser/run", {
            "url": url,
            "actions": arguments.get("actions") or [],
        })
    except Exception as error:  # noqa: BLE001
        return ToolResult.failure(call_id, "browse", str(error))

    text = (body.get("text") or "").strip()
    report = [f"opened {body.get('final_url', url)}", f"title: {body.get('title', '(none)')}"]
    if text:
        report.append(f"page text:\n{text[:12_000]}")

    artifacts: list[FileArtifact] = []
    shot = body.get("screenshot_base64")
    if shot:
        import base64

        target = _vault() / f"screenshot-{int(time.time())}.png"
        target.write_bytes(base64.b64decode(shot))
        artifacts.append(_artifact(target, "image/png"))

    return ToolResult(call_id=call_id, name="browse", ok=True,
                      content="\n\n".join(report), artifacts=artifacts)


# ──────────────────────────────────────────────────────────────── create_file ──


@tool(
    name="create_file",
    description=(
        "Create a real downloadable file: markdown, csv, json, html, txt, svg, or a "
        "Python/JS script. The user gets a download card. For PDF/DOCX/XLSX/PPTX, "
        "write a .py file with create_file and then run it with run_python."
    ),
    parameters={
        "type": "object",
        "properties": {
            "name": {"type": "string", "description": "Filename with extension, e.g. report.md"},
            "content": {"type": "string", "description": "Full file content."},
        },
        "required": ["name", "content"],
    },
)
async def create_file(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    name = _safe_name(str(arguments.get("name", "")))
    content = str(arguments.get("content", ""))
    if not name or "." not in name:
        return ToolResult.failure(call_id, "create_file", "name needs an extension, e.g. notes.md")

    target = _vault() / name
    target.write_text(content, encoding="utf-8")
    return ToolResult(
        call_id=call_id,
        name="create_file",
        ok=True,
        content=f"Created {name} ({len(content)} characters, {target.stat().st_size} bytes).",
        artifacts=[_artifact(target, _mime_for(name))],
    )


MIME = {
    ".md": "text/markdown",
    ".txt": "text/plain",
    ".csv": "text/csv",
    ".json": "application/json",
    ".html": "text/html",
    ".svg": "image/svg+xml",
    ".py": "text/x-python",
    ".js": "text/javascript",
    ".zip": "application/zip",
    ".pdf": "application/pdf",
}


def _mime_for(name: str) -> str:
    return MIME.get(Path(name).suffix.lower(), "application/octet-stream")


@tool(
    name="make_archive",
    description="Bundle existing generated files into one .zip the user can download.",
    parameters={
        "type": "object",
        "properties": {
            "name": {"type": "string", "description": "Archive filename, e.g. project.zip"},
            "files": {"type": "array", "items": {"type": "string"}, "description": "Vault filenames."},
        },
        "required": ["name", "files"],
    },
)
async def make_archive(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    name = _safe_name(str(arguments.get("name", "archive.zip")))
    if not name.endswith(".zip"):
        name += ".zip"
    wanted = [str(item) for item in (arguments.get("files") or [])]
    if not wanted:
        return ToolResult.failure(call_id, "make_archive", "files is required")

    target = _vault() / name
    packed: list[str] = []
    missing: list[str] = []
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as archive:
        for item in wanted:
            source = _vault() / _safe_name(item)
            if source.is_file():
                archive.write(source, arcname=source.name)
                packed.append(source.name)
            else:
                missing.append(item)

    if not packed:
        target.unlink(missing_ok=True)
        return ToolResult.failure(call_id, "make_archive", f"none of those files exist: {missing}")

    note = f"Packed {len(packed)} file(s) into {name}."
    if missing:
        note += f" Missing: {', '.join(missing)}."
    return ToolResult(call_id=call_id, name="make_archive", ok=True, content=note,
                      artifacts=[_artifact(target, "application/zip")])


# ─────────────────────────────────────────────────────────────────── budget ──


@tool(
    name="estimate_cost",
    description=(
        "Estimate tokens and USD for a job before running it (for example analysing "
        "15 videos). Use before anything expensive and state the number plainly."
    ),
    parameters={
        "type": "object",
        "properties": {
            "images": {"type": "integer", "description": "How many images."},
            "videos": {"type": "integer", "description": "How many videos."},
            "approx_minutes": {"type": "number", "description": "Total video minutes."},
            "documents": {"type": "integer", "description": "How many documents."},
        },
    },
)
async def estimate_cost(*, call_id: str, arguments: dict[str, Any], config: LLMConfig) -> ToolResult:
    images = int(arguments.get("images") or 0)
    videos = int(arguments.get("videos") or 0)
    minutes = float(arguments.get("approx_minutes") or 0)
    documents = int(arguments.get("documents") or 0)

    # Order-of-magnitude figures: a downscaled image is ~1100 tokens, one video
    # keyframe the same, a minute of audio ~1300, a page of text ~500.
    image_tokens = images * 1100
    video_keyframes = videos * 12
    video_tokens = video_keyframes * 1100 + int(minutes * 1300)
    document_tokens = documents * 1500
    total = image_tokens + video_tokens + document_tokens
    # Map-reduce summarisation roughly doubles the bill.
    total = int(total * 1.9)

    cost = total * (config.price_in + config.price_out) / 2 / 1_000_000
    return ToolResult(
        call_id=call_id,
        name="estimate_cost",
        ok=True,
        content=(
            f"Estimated {total:,} tokens (~${cost:.4f} at current prices) for "
            f"{images} image(s), {videos} video(s) ({minutes:g} min), {documents} document(s).\n"
            f"This is an order-of-magnitude estimate, not a quote."
        ),
    )


# ────────────────────────────────────────────────────────────────── registry ──


def available() -> dict[str, Any]:
    """What this deployment can actually do, shown on the settings page."""
    return {
        "tools": sorted(REGISTRY),
        "vault": str(_vault()),
        "backend_configured": bool(BACKEND_URL),
        "backend_url": BACKEND_URL or None,
        "files": len(list(_vault().glob("*"))) if _vault().exists() else 0,
    }
