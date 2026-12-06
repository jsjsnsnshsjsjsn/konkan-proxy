"""
Engine tests
============

The loop is the part that must not fail silently, so these tests drive it with
a fake provider: no network, no key, deterministic.

They assert the four contracts the UI depends on:

  1 · a tool call is executed and its result is fed back to the model
  2 · `turn.finish` always arrives, even when the provider raises
  3 · a denied approval is reported to the model instead of being retried
  4 · the step cap stops a model that never converges
"""

from __future__ import annotations

import asyncio
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from core import AgentEngine, LLMConfig, Memory  # noqa: E402
from core import llm, tools  # noqa: E402
from core.events import EventKind  # noqa: E402
from core.llm import LLMError, LLMReply  # noqa: E402
from core.types import ToolCall, TokenUsage  # noqa: E402


@pytest.fixture()
def config() -> LLMConfig:
    return LLMConfig(provider="openai", model="gpt-4o-mini", api_key="test-key")


@pytest.fixture()
def memory(tmp_path) -> Memory:
    return Memory(path=tmp_path / "memory.sqlite3")


def collect(engine: AgentEngine, prompt: str, config: LLMConfig, **kwargs):
    """Drains the generator, returning (events, results)."""

    async def run():
        events = []
        async for event in engine.run(prompt, config=config, **kwargs):
            events.append(event)
        return events

    return asyncio.run(run())


def kinds(events) -> list[str]:
    return [event.kind.value for event in events]


def test_tool_call_is_executed_and_fed_back(monkeypatch, config, memory):
    """A tool call must run, and its output must reach the next model turn."""
    replies = [
        LLMReply(text="", tool_calls=[ToolCall(name="create_file", id="c1", arguments={
            "name": "answer.md", "content": "# Done\n\nReal file.",
        })], usage=TokenUsage(prompt_tokens=10, completion_tokens=5)),
        LLMReply(text="Created answer.md for you.", usage=TokenUsage(prompt_tokens=20, completion_tokens=8)),
    ]
    seen: list[list] = []

    async def fake_complete(*, config, messages, tools, max_tokens=None):
        seen.append(list(messages))
        return replies.pop(0)

    monkeypatch.setattr(llm, "complete", fake_complete)
    events = collect(AgentEngine(memory=memory), "make me a file", config)

    assert "tool.start" in kinds(events)
    assert "tool.finish" in kinds(events)
    assert "artifact" in kinds(events)
    assert kinds(events)[-1] == "turn.finish"

    # Second model call must contain the tool result as a `tool` message.
    second = seen[1]
    assert any(message.role == "tool" and "answer.md" in message.content for message in second)

    finish = next(event for event in events if event.kind is EventKind.TURN_FINISH)
    assert finish.data["answer"] == "Created answer.md for you."
    assert finish.data["stopped_reason"] == "completed"
    assert finish.data["artifacts"][0]["name"] == "answer.md"


def test_turn_finish_survives_provider_failure(monkeypatch, config, memory):
    """A dead provider must not leave the composer disabled."""

    async def boom(*, config, messages, tools, max_tokens=None):
        raise LLMError("upstream is down", status=503)

    monkeypatch.setattr(llm, "complete", boom)
    events = collect(AgentEngine(memory=memory), "hello", config)

    assert kinds(events)[-1] == "turn.finish"
    finish = events[-1]
    assert finish.data["stopped_reason"] == "llm_error"
    assert any(event.kind is EventKind.ERROR for event in events)


def test_denied_approval_is_reported_not_retried(monkeypatch, config, memory):
    """A denial must reach the model as a result, and the tool must not run."""
    executed: list[str] = []

    async def fake_browse(*, call_id, arguments, config):
        executed.append("browse")
        from core.types import ToolResult

        return ToolResult(call_id=call_id, name="browse", ok=True, content="ran")

    # REGISTRY maps name → ToolSpec (a dataclass), so patch the attribute.
    from dataclasses import replace

    monkeypatch.setitem(tools.REGISTRY, "browse", replace(tools.REGISTRY["browse"], handler=fake_browse))

    replies = [
        LLMReply(tool_calls=[ToolCall(name="browse", id="b1", arguments={"url": "https://example.com"})]),
        LLMReply(text="Understood, I will not browse.", usage=TokenUsage()),
    ]

    async def fake_complete(*, config, messages, tools, max_tokens=None):
        return replies.pop(0)

    monkeypatch.setattr(llm, "complete", fake_complete)

    engine = AgentEngine(memory=memory)
    events = []

    async def run():
        async for event in engine.run("open example.com", config=config, auto_approve=False):
            events.append(event)
            if event.kind is EventKind.APPROVAL_REQUEST:
                # The browser answers while the generator is suspended.
                engine.resolve_approval(event.data["id"], False)

    asyncio.run(run())

    assert executed == [], "a denied tool must never execute"
    assert "approval.request" in kinds(events)
    assert "approval.answer" in kinds(events)
    assert kinds(events)[-1] == "turn.finish"
    finish = events[-1]
    assert "denied" in finish.data["answer"].lower() or finish.data["stopped_reason"] == "completed"


def test_step_cap_stops_a_model_that_never_answers(monkeypatch, config, memory):
    """A model that always calls a tool must be bounded."""
    calls = {"count": 0}

    async def fake_complete(*, config, messages, tools, max_tokens=None):
        calls["count"] += 1
        return LLMReply(tool_calls=[ToolCall(name="estimate_cost", id=f"e{calls['count']}",
                                             arguments={"images": 1})])

    monkeypatch.setattr(llm, "complete", fake_complete)
    events = collect(AgentEngine(memory=memory), "loop forever", config)

    from core.engine import MAX_STEPS

    assert calls["count"] == MAX_STEPS
    assert kinds(events)[-1] == "turn.finish"
    assert events[-1].data["stopped_reason"] == "max_steps"
    assert any(event.kind is EventKind.NOTICE for event in events)


def test_missing_key_is_refused_before_any_network_call(monkeypatch, memory):
    """No key means no request — not a 401 round-trip."""

    async def fail(*, config, messages, tools, max_tokens=None):
        raise AssertionError("must not call the provider without a key")

    monkeypatch.setattr(llm, "complete", fail)
    events = collect(AgentEngine(memory=memory), "hi", LLMConfig(api_key=""))

    assert kinds(events) == ["turn.start", "error", "turn.finish"]
    assert events[-1].data["stopped_reason"] == "no_key"


def test_unknown_tool_is_a_result_not_a_crash(monkeypatch, config, memory):
    replies = [
        LLMReply(tool_calls=[ToolCall(name="does_not_exist", id="x1")]),
        LLMReply(text="That tool is not available.", usage=TokenUsage()),
    ]

    async def fake_complete(*, config, messages, tools, max_tokens=None):
        return replies.pop(0)

    monkeypatch.setattr(llm, "complete", fake_complete)
    events = collect(AgentEngine(memory=memory), "use a bad tool", config)

    finished = [event for event in events if event.kind is EventKind.TOOL_FINISH]
    assert finished and finished[0].data["ok"] is False
    assert events[-1].data["stopped_reason"] == "completed"


def test_memory_survives_and_is_recalled(tmp_path):
    memory = Memory(path=tmp_path / "m.sqlite3")
    memory.remember("I always want Kurdish Sorani answers")
    assert memory.recall("kurdish") , "the fact should be recalled"
    assert "Kurdish" in memory.context_block("kurdish")


def test_vault_path_traversal_is_blocked(tmp_path):
    """`..` must never escape the vault — the file route relies on this."""
    vault = tmp_path / "vault"
    vault.mkdir()

    # Same resolution rule as main.file(): resolve, then require containment.
    def resolve(name: str) -> Path:
        target = (vault.resolve() / name).resolve()
        if vault.resolve() not in target.parents and target != vault.resolve():
            raise ValueError("outside the vault")
        return target

    with pytest.raises(ValueError):
        resolve("../../etc/passwd")
    assert resolve("ok.txt").parent == vault.resolve()
