"""
ApexAgent · agent core
======================

The same plan-and-execute loop the iOS app ran in Swift, re-expressed for a web
server. The shape is deliberately unchanged, because it is what makes the agent
survive real work:

    plan → act (parallel tools) → observe → correct → answer

Nothing here is a placeholder. Every path is executable, every error is
recoverable, and every irreversible step can be gated behind human approval.

Layout
──────
  llm.py        provider-agnostic chat/messages, streaming, tool calls
  types.py      the wire types shared with the UI
  tools.py      the tool surface the model is allowed to call
  engine.py     plan-and-execute loop, budgets, approval gate, recovery
  memory.py     durable facts across turns
  events.py     the event stream the browser renders
"""

from .types import (
    ApprovalRequest,
    ChatMessage,
    FileArtifact,
    LLMConfig,
    ToolCall,
    ToolResult,
    TokenUsage,
    Turn,
)
from .events import Event, EventKind
from .memory import Memory
from .engine import AgentEngine, RunResult

__all__ = [
    "AgentEngine",
    "ApprovalRequest",
    "ChatMessage",
    "Event",
    "EventKind",
    "FileArtifact",
    "LLMConfig",
    "Memory",
    "RunResult",
    "TokenUsage",
    "ToolCall",
    "ToolResult",
    "Turn",
]
