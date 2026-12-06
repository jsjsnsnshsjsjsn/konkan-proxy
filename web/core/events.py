"""
Event stream
============

The browser watches a run through Server-Sent Events. Every event is one JSON
line, because a stream that cannot be parsed halfway is a stream that leaves the
UI stuck.

The ordering contract matters more than the payloads:

    turn.start
      step.start                 (one per model turn)
        thinking                 (0..n, streaming text)
        tool.start
        tool.finish              (always emitted, even on failure)
        approval.request         (blocks until turn.decision arrives)
        approval.answer
      step.finish
    turn.finish                  (always last, even on error)

`turn.finish` is emitted from a `finally` block in the engine. If it could be
skipped, a failed run would leave the compose box disabled forever.
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from enum import StrEnum
from typing import Any


class EventKind(StrEnum):
    TURN_START = "turn.start"
    TURN_FINISH = "turn.finish"
    STEP_START = "step.start"
    STEP_FINISH = "step.finish"
    THINKING = "thinking"
    TOOL_START = "tool.start"
    TOOL_FINISH = "tool.finish"
    APPROVAL_REQUEST = "approval.request"
    APPROVAL_ANSWER = "approval.answer"
    ARTIFACT = "artifact"
    USAGE = "usage"
    PLAN = "plan"
    ERROR = "error"
    NOTICE = "notice"


@dataclass(slots=True)
class Event:
    kind: EventKind
    data: dict[str, Any] = field(default_factory=dict)

    def to_sse(self) -> str:
        """One SSE frame: an `event:` name and a JSON `data:` line."""
        payload = json.dumps(self.data, ensure_ascii=False, default=str)
        return f"event: {self.kind.value}\ndata: {payload}\n\n"

    def to_dict(self) -> dict[str, Any]:
        return {"event": self.kind.value, "data": self.data}


def parse_client_event(raw: str) -> Event | None:
    """Reads one client→server message (approval decisions, cancellations)."""
    try:
        payload = json.loads(raw)
    except json.JSONDecodeError:
        return None
    if not isinstance(payload, dict):
        return None
    kind = payload.get("event")
    data = payload.get("data")
    if not isinstance(kind, str) or not isinstance(data, dict):
        return None
    try:
        return Event(EventKind(kind), data)
    except ValueError:
        return None
