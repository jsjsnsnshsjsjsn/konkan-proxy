"""
Wire types
==========

Small, explicit dataclasses. They are the contract between the engine, the
tools, and the browser — so they stay serialisable and free of behaviour.
"""

from __future__ import annotations

import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Literal

Role = Literal["system", "user", "assistant", "tool"]


def _id(prefix: str) -> str:
    return f"{prefix}_{uuid.uuid4().hex[:12]}"


@dataclass(slots=True)
class TokenUsage:
    """Token and cost accounting.

    Prices are USD per million tokens and default to zero: an unknown model
    must never invent a cost, so the UI shows "not priced" instead of a
    confident wrong number.
    """

    prompt_tokens: int = 0
    completion_tokens: int = 0
    cost_usd: float = 0.0

    @property
    def total_tokens(self) -> int:
        return self.prompt_tokens + self.completion_tokens

    def add(self, other: "TokenUsage") -> None:
        self.prompt_tokens += other.prompt_tokens
        self.completion_tokens += other.completion_tokens
        self.cost_usd += other.cost_usd

    def to_dict(self) -> dict[str, Any]:
        return {
            "prompt_tokens": self.prompt_tokens,
            "completion_tokens": self.completion_tokens,
            "total_tokens": self.total_tokens,
            "cost_usd": round(self.cost_usd, 6),
        }


@dataclass(slots=True)
class ChatMessage:
    role: Role
    content: str = ""
    # Assistant turns carry the tool calls they requested; tool turns carry the
    # id they answer. Keeping both on one type avoids a parallel array that can
    # drift out of step with the transcript.
    tool_calls: list["ToolCall"] = field(default_factory=list)
    tool_call_id: str | None = None
    name: str | None = None

    def to_provider(self) -> dict[str, Any]:
        """Provider-neutral shape; llm.py adapts it per vendor."""
        message: dict[str, Any] = {"role": self.role, "content": self.content}
        if self.tool_calls:
            message["tool_calls"] = [call.to_provider() for call in self.tool_calls]
        if self.tool_call_id:
            message["tool_call_id"] = self.tool_call_id
        if self.name:
            message["name"] = self.name
        return message


@dataclass(slots=True)
class ToolCall:
    name: str
    arguments: dict[str, Any] = field(default_factory=dict)
    id: str = field(default_factory=lambda: _id("call"))

    def to_provider(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "type": "function",
            "function": {"name": self.name, "arguments": _json(self.arguments)},
        }


@dataclass(slots=True)
class ToolResult:
    call_id: str
    name: str
    ok: bool
    content: str
    # Files the tool produced, surfaced in the UI as download cards.
    artifacts: list["FileArtifact"] = field(default_factory=list)
    duration_ms: int = 0
    error: str | None = None

    @classmethod
    def failure(cls, call_id: str, name: str, error: str) -> "ToolResult":
        """Failures are values, never exceptions.

        A tool that raises would abort the loop and lose the plan. Returning a
        failure lets the model read what went wrong and try again — which is
        the whole point of a ReAct loop.
        """
        return cls(call_id=call_id, name=name, ok=False,
                   content=f"ERROR: {error}", error=error)

    def to_dict(self) -> dict[str, Any]:
        return {
            "call_id": self.call_id,
            "name": self.name,
            "ok": self.ok,
            "content": self.content,
            "error": self.error,
            "duration_ms": self.duration_ms,
            "artifacts": [artifact.to_dict() for artifact in self.artifacts],
        }


@dataclass(slots=True)
class FileArtifact:
    name: str
    path: str
    mime: str
    size_bytes: int = 0
    preview: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "path": self.path,
            "mime": self.mime,
            "size_bytes": self.size_bytes,
            "preview": self.preview,
            "url": f"/files/{self.name}",
        }


@dataclass(slots=True)
class ApprovalRequest:
    """A pause point.

    `risk` drives the colour of the approval card and nothing else — the user
    decides, not the score.
    """

    id: str = field(default_factory=lambda: _id("approval"))
    tool: str = ""
    summary: str = ""
    detail: str = ""
    risk: Literal["low", "medium", "high"] = "medium"
    arguments: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "tool": self.tool,
            "summary": self.summary,
            "detail": self.detail,
            "risk": self.risk,
            "arguments": self.arguments,
        }


@dataclass(slots=True)
class LLMConfig:
    """A resolved provider configuration.

    Never persisted to disk and never logged: the key lives in the browser's
    own settings store and arrives with each request, so the server is
    stateless with respect to credentials.
    """

    provider: str = "openai"
    model: str = "gpt-4o-mini"
    api_key: str = ""
    base_url: str = ""
    temperature: float = 0.2
    max_tokens: int = 4096

    # USD per million tokens, used only for the spend estimate.
    price_in: float = 0.0
    price_out: float = 0.0

    def cost(self, usage: TokenUsage) -> float:
        return (
            usage.prompt_tokens * self.price_in / 1_000_000
            + usage.completion_tokens * self.price_out / 1_000_000
        )


@dataclass(slots=True)
class Turn:
    """One completed user→assistant exchange, as the browser sees it."""

    id: str = field(default_factory=lambda: _id("turn"))
    prompt: str = ""
    answer: str = ""
    started_at: float = field(default_factory=time.time)
    finished_at: float | None = None
    usage: TokenUsage = field(default_factory=TokenUsage)
    tool_results: list[ToolResult] = field(default_factory=list)


def _json(value: Any) -> str:
    import json

    try:
        return json.dumps(value, ensure_ascii=False)
    except (TypeError, ValueError):
        return "{}"
