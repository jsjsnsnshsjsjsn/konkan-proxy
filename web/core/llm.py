"""
LLM transport
=============

One interface, four providers, no vendor SDK. The reason is not purity: an
agent whose tool-calling loop is pinned to one API cannot fall back when that
API is rate-limited, and `httpx` is already a dependency of the backend.

    provider="openai"       OpenAI, and anything OpenAI-compatible
                            (DeepSeek, Groq, Together, OpenRouter, vLLM, Ollama)
    provider="anthropic"    Claude Messages API
    provider="google"       Gemini generateContent

Everything a caller needs to know:

  · `complete()` returns an `LLMReply` — text, tool calls, usage — or raises
    `LLMError` with a message worth showing to a person.
  · Retries happen here, not in the engine: a 429 is transport noise, and the
    loop above should never see it.
  · Keys are passed in per call. Nothing is cached, written, or logged.
"""

from __future__ import annotations

import asyncio
import json
import random
from dataclasses import dataclass, field
from typing import Any

import httpx

from .types import ChatMessage, LLMConfig, ToolCall, TokenUsage

# Attempts per request. 429 and 5xx are worth retrying; 400 and 401 are not.
MAX_ATTEMPTS = 4
RETRY_STATUS = {408, 409, 425, 429, 500, 502, 503, 504}
TIMEOUT = httpx.Timeout(connect=15.0, read=180.0, write=60.0, pool=15.0)


class LLMError(RuntimeError):
    """A provider failure with a message a human can act on."""

    def __init__(self, message: str, *, status: int | None = None) -> None:
        super().__init__(message)
        self.status = status


@dataclass(slots=True)
class LLMReply:
    text: str = ""
    tool_calls: list[ToolCall] = field(default_factory=list)
    usage: TokenUsage = field(default_factory=TokenUsage)
    finish_reason: str = "stop"

    @property
    def wants_tools(self) -> bool:
        return bool(self.tool_calls)


# ─────────────────────────────────────────────────────────── provider tables ──

DEFAULT_BASE_URLS = {
    "openai": "https://api.openai.com/v1",
    "anthropic": "https://api.anthropic.com/v1",
    "google": "https://generativelanguage.googleapis.com/v1beta",
}

# USD per million tokens. Unknown models are priced at zero rather than guessed,
# so the spend estimate is honest about what it does not know.
PRICING: dict[str, tuple[float, float]] = {
    "gpt-4o": (2.50, 10.00),
    "gpt-4o-mini": (0.15, 0.60),
    "gpt-4.1": (2.00, 8.00),
    "o4-mini": (1.10, 4.40),
    "claude-sonnet-4-20250514": (3.00, 15.00),
    "claude-3-7-sonnet-latest": (3.00, 15.00),
    "claude-3-5-haiku-latest": (0.80, 4.00),
    "gemini-3.8-flash": (1.50, 7.50),
    "gemini-3.7-flash": (1.50, 7.50),
    "gemini-3.6-flash": (1.50, 7.50),
    "gemini-3.5-flash-lite": (0.30, 2.50),
    "gemini-3.5-flash": (1.50, 7.50),
    "gemini-3.1-flash-lite": (0.30, 2.50),
    "gemini-3.1-pro-preview": (2.00, 12.00),
    "deepseek-chat": (0.27, 1.10),
}


def price_for(model: str) -> tuple[float, float]:
    """Longest-prefix match, so `gpt-4o-2024-08-06` still finds `gpt-4o`."""
    if model in PRICING:
        return PRICING[model]
    for name in sorted(PRICING, key=len, reverse=True):
        if model.startswith(name):
            return PRICING[name]
    return (0.0, 0.0)


# ─────────────────────────────────────────────────────────────────── adapter ──


async def complete(
    *,
    config: LLMConfig,
    messages: list[ChatMessage],
    tools: list[dict[str, Any]],
    max_tokens: int | None = None,
) -> LLMReply:
    """Calls the configured provider once, with retries."""
    provider = config.provider.lower()
    if provider in {"openai", "deepseek", "groq", "together", "openrouter", "custom"}:
        return await _openai_compatible(config, messages, tools, max_tokens)
    if provider == "anthropic":
        return await _anthropic(config, messages, tools, max_tokens)
    if provider in {"google", "gemini"}:
        return await _gemini(config, messages, tools, max_tokens)
    raise LLMError(f"Unknown provider {config.provider!r}.")


async def _post(url: str, *, headers: dict[str, str], payload: dict[str, Any]) -> dict[str, Any]:
    """POST with exponential backoff and a body worth reading on failure."""
    delay = 1.2
    last: str = "no attempt made"
    async with httpx.AsyncClient(timeout=TIMEOUT) as client:
        for attempt in range(1, MAX_ATTEMPTS + 1):
            try:
                response = await client.post(url, headers=headers, json=payload)
            except httpx.TimeoutException:
                last = "the provider did not respond in time"
            except httpx.HTTPError as error:
                last = f"network error: {error}"
            else:
                if response.status_code == 200:
                    try:
                        return response.json()
                    except json.JSONDecodeError:
                        raise LLMError("The provider returned malformed JSON.") from None

                detail = _error_detail(response)
                if response.status_code not in RETRY_STATUS:
                    raise LLMError(detail, status=response.status_code)

                last = detail
                # A 429 usually carries a Retry-After; respect it when short.
                retry_after = response.headers.get("retry-after")
                if retry_after and retry_after.isdigit() and int(retry_after) <= 20:
                    delay = max(delay, float(retry_after))

            if attempt < MAX_ATTEMPTS:
                await asyncio.sleep(delay + random.uniform(0, 0.4))
                delay = min(delay * 2, 20.0)

    raise LLMError(last)


def _error_detail(response: httpx.Response) -> str:
    try:
        payload = response.json()
    except Exception:  # noqa: BLE001
        return f"HTTP {response.status_code}: {response.text[:300]}"
    error = payload.get("error") if isinstance(payload, dict) else None
    if isinstance(error, dict) and error.get("message"):
        return f"{error['message']} (HTTP {response.status_code})"
    if isinstance(error, str):
        return f"{error} (HTTP {response.status_code})"
    if isinstance(payload, dict) and payload.get("message"):
        return f"{payload['message']} (HTTP {response.status_code})"
    return f"HTTP {response.status_code}: {json.dumps(payload)[:300]}"


# ────────────────────────────────────────────────────── OpenAI-compatible ──


async def _openai_compatible(
    config: LLMConfig,
    messages: list[ChatMessage],
    tools: list[dict[str, Any]],
    max_tokens: int | None,
) -> LLMReply:
    base = (config.base_url or DEFAULT_BASE_URLS["openai"]).rstrip("/")
    payload: dict[str, Any] = {
        "model": config.model,
        "messages": [_openai_message(message) for message in messages],
        "temperature": config.temperature,
        "max_tokens": max_tokens or config.max_tokens,
    }
    if tools:
        payload["tools"] = [{"type": "function", "function": tool} for tool in tools]
        payload["tool_choice"] = "auto"

    body = await _post(
        f"{base}/chat/completions",
        headers={"Authorization": f"Bearer {config.api_key}", "Content-Type": "application/json"},
        payload=payload,
    )

    choices = body.get("choices") or []
    if not choices:
        raise LLMError("The provider returned no choices.")
    message = choices[0].get("message") or {}

    calls: list[ToolCall] = []
    for raw in message.get("tool_calls") or []:
        function = raw.get("function") or {}
        calls.append(
            ToolCall(
                name=function.get("name", ""),
                arguments=_loads(function.get("arguments")),
                id=raw.get("id") or "",
            )
        )

    usage = body.get("usage") or {}
    return LLMReply(
        text=message.get("content") or "",
        tool_calls=calls,
        usage=TokenUsage(
            prompt_tokens=int(usage.get("prompt_tokens") or 0),
            completion_tokens=int(usage.get("completion_tokens") or 0),
        ),
        finish_reason=choices[0].get("finish_reason") or "stop",
    )


def _openai_message(message: ChatMessage) -> dict[str, Any]:
    if message.role == "tool":
        return {
            "role": "tool",
            "tool_call_id": message.tool_call_id or "",
            "content": message.content,
        }
    shaped = message.to_provider()
    # OpenAI rejects `content: null` together with tool_calls on some models.
    if shaped.get("content") is None:
        shaped["content"] = ""
    return shaped


# ─────────────────────────────────────────────────────────────── Anthropic ──


async def _anthropic(
    config: LLMConfig,
    messages: list[ChatMessage],
    tools: list[dict[str, Any]],
    max_tokens: int | None,
) -> LLMReply:
    base = (config.base_url or DEFAULT_BASE_URLS["anthropic"]).rstrip("/")

    system = "\n\n".join(m.content for m in messages if m.role == "system")
    turns = [_anthropic_message(m) for m in messages if m.role != "system"]

    # Anthropic requires strictly alternating user/assistant turns and merges
    # consecutive tool results into one user turn.
    merged: list[dict[str, Any]] = []
    for turn in turns:
        if merged and merged[-1]["role"] == turn["role"]:
            previous = merged[-1]["content"]
            if isinstance(previous, str) and isinstance(turn["content"], str):
                merged[-1]["content"] = f"{previous}\n\n{turn['content']}"
            else:
                merged[-1]["content"] = _as_blocks(previous) + _as_blocks(turn["content"])
        else:
            merged.append(turn)

    payload: dict[str, Any] = {
        "model": config.model,
        "max_tokens": max_tokens or config.max_tokens,
        "temperature": config.temperature,
        "messages": merged,
    }
    if system:
        payload["system"] = system
    if tools:
        payload["tools"] = [
            {
                "name": tool["name"],
                "description": tool.get("description", ""),
                "input_schema": tool.get("parameters") or {"type": "object", "properties": {}},
            }
            for tool in tools
        ]

    body = await _post(
        f"{base}/messages",
        headers={
            "x-api-key": config.api_key,
            "anthropic-version": "2023-06-01",
            "Content-Type": "application/json",
        },
        payload=payload,
    )

    text_parts: list[str] = []
    calls: list[ToolCall] = []
    for block in body.get("content") or []:
        if block.get("type") == "text":
            text_parts.append(block.get("text", ""))
        elif block.get("type") == "tool_use":
            calls.append(
                ToolCall(
                    name=block.get("name", ""),
                    arguments=block.get("input") or {},
                    id=block.get("id") or "",
                )
            )

    usage = body.get("usage") or {}
    return LLMReply(
        text="".join(text_parts),
        tool_calls=calls,
        usage=TokenUsage(
            prompt_tokens=int(usage.get("input_tokens") or 0),
            completion_tokens=int(usage.get("output_tokens") or 0),
        ),
        finish_reason=body.get("stop_reason") or "stop",
    )


def _anthropic_message(message: ChatMessage) -> dict[str, Any]:
    if message.role == "tool":
        return {
            "role": "user",
            "content": [
                {
                    "type": "tool_result",
                    "tool_use_id": message.tool_call_id or "",
                    "content": message.content,
                }
            ],
        }
    if message.role == "assistant" and message.tool_calls:
        blocks: list[dict[str, Any]] = []
        if message.content:
            blocks.append({"type": "text", "text": message.content})
        blocks.extend(
            {
                "type": "tool_use",
                "id": call.id,
                "name": call.name,
                "input": call.arguments,
            }
            for call in message.tool_calls
        )
        return {"role": "assistant", "content": blocks}
    return {"role": message.role, "content": message.content}


def _as_blocks(content: Any) -> list[dict[str, Any]]:
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    return list(content)


# ────────────────────────────────────────────────────────────────── Gemini ──


async def _gemini(
    config: LLMConfig,
    messages: list[ChatMessage],
    tools: list[dict[str, Any]],
    max_tokens: int | None,
) -> LLMReply:
    base = (config.base_url or DEFAULT_BASE_URLS["google"]).rstrip("/")

    system = "\n\n".join(m.content for m in messages if m.role == "system")
    contents = [_gemini_content(m) for m in messages if m.role != "system"]

    generation: dict[str, Any] = {
        "temperature": config.temperature,
        "maxOutputTokens": max_tokens or config.max_tokens,
    }

    payload: dict[str, Any] = {"contents": contents}
    if system:
        payload["systemInstruction"] = {"parts": [{"text": system}]}
    if tools:
        payload["tools"] = [{"functionDeclarations": [_gemini_tool(tool) for tool in tools]}]
        payload["toolConfig"] = {"functionCallingConfig": {"mode": "AUTO"}}
    payload["generationConfig"] = generation

    # Auth header, not `?key=`. Since May 2026 AI Studio issues *authorization*
    # keys ("AQ." prefix) rather than the old "AIza" traffic keys, and the query
    # parameter path does not carry them reliably. The header works for both
    # key types, so it is the only form worth sending.
    body = await _post(
        f"{base}/models/{_gemini_model(config.model)}:generateContent",
        headers={
            "Authorization": f"Bearer {config.api_key}",
            "x-goog-api-key": config.api_key,
            "Content-Type": "application/json",
        },
        payload=payload,
    )

    candidates = body.get("candidates") or []
    if not candidates:
        blocked = (body.get("promptFeedback") or {}).get("blockReason")
        raise LLMError(f"Gemini returned no candidates{f' ({blocked})' if blocked else ''}.")

    text_parts: list[str] = []
    calls: list[ToolCall] = []
    for part in (candidates[0].get("content") or {}).get("parts") or []:
        if "text" in part:
            text_parts.append(part["text"])
        elif "functionCall" in part:
            function = part["functionCall"]
            calls.append(
                ToolCall(
                    name=function.get("name", ""),
                    arguments=function.get("args") or {},
                )
            )

    usage = body.get("usageMetadata") or {}
    return LLMReply(
        text="".join(text_parts),
        tool_calls=calls,
        usage=TokenUsage(
            prompt_tokens=int(usage.get("promptTokenCount") or 0),
            completion_tokens=int(usage.get("candidatesTokenCount") or 0),
        ),
        finish_reason=candidates[0].get("finishReason") or "STOP",
    )


def _gemini_model(model: str) -> str:
    """Normalises a model id.

    Users paste whatever the Gemini dashboard shows — `models/gemini-3.8-flash`,
    or just `3.8-flash`. Both must work, because a 404 on the model name is the
    least informative error the API can give.
    """
    name = (model or "").strip()
    if name.startswith("models/"):
        name = name[len("models/"):]
    if name and not name.startswith("gemini"):
        name = "gemini-" + name.lstrip("-")
    return name or "gemini-3.8-flash"


def describe_key(provider: str, key: str) -> str:
    """A non-revealing sanity check, returned to the UI before the first call.

    The single most common failure is pasting the *masked* key that AI Studio
    shows in the list view, which is shorter than the real one and contains a
    bullet or an ellipsis.
    """
    key = (key or "").strip()
    if not key:
        return "no key"
    if any(ch in key for ch in "•…"):
        return "that looks like the masked key from the list view — open the key and use Copy key"
    if len(key) < 30:
        return f"that key is only {len(key)} characters — it is probably truncated"
    if provider in {"google", "gemini"} and key.startswith("AIza"):
        return "old-style AIza key — still works, but unrestricted ones are being rejected; an AQ. auth key is safer"
    if provider in {"google", "gemini"} and key.startswith("AQ."):
        return "ok (Google auth key)"
    if provider == "openai" and not key.startswith("sk-"):
        return "ok, but OpenAI keys normally start with sk-"
    return "ok"


def _gemini_content(message: ChatMessage) -> dict[str, Any]:
    if message.role == "tool":
        return {
            "role": "user",
            "parts": [
                {
                    "functionResponse": {
                        "name": message.name or "tool",
                        "response": {"result": message.content},
                    }
                }
            ],
        }
    if message.role == "assistant" and message.tool_calls:
        parts: list[dict[str, Any]] = []
        if message.content:
            parts.append({"text": message.content})
        parts.extend(
            {"functionCall": {"name": call.name, "args": call.arguments}}
            for call in message.tool_calls
        )
        return {"role": "model", "parts": parts}
    return {
        "role": "model" if message.role == "assistant" else "user",
        "parts": [{"text": message.content}],
    }


def _gemini_tool(tool: dict[str, Any]) -> dict[str, Any]:
    """Gemini rejects JSON-Schema keywords it does not model, so schemas are
    reduced to the subset it accepts rather than sent raw."""
    schema = tool.get("parameters") or {}
    properties: dict[str, Any] = {}
    for name, spec in (schema.get("properties") or {}).items():
        cleaned: dict[str, Any] = {"type": str(spec.get("type", "string")).upper()}
        if spec.get("description"):
            cleaned["description"] = spec["description"]
        if spec.get("items"):
            cleaned["items"] = {"type": str(spec["items"].get("type", "string")).upper()}
        properties[name] = cleaned
    return {
        "name": tool["name"],
        "description": tool.get("description", ""),
        "parameters": {
            "type": "OBJECT",
            "properties": properties,
            "required": schema.get("required", []),
        },
    }


def _loads(raw: Any) -> dict[str, Any]:
    """Tool arguments arrive as a JSON string on OpenAI, an object elsewhere."""
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw.strip():
        return {}
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        return {}
    return parsed if isinstance(parsed, dict) else {}
