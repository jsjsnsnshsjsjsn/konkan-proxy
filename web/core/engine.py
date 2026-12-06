"""
Agent engine
============

The loop, and the budgets that keep it honest.

    plan ─┐
          ├─→ model ─→ tool calls ─→ results ─┐
          │            ↑                     │
          └────────────┴─── until it answers ┘

Design choices that matter, each one earned by a failure mode:

**Failures are fed back, not raised.** A tool that throws would lose the plan.
Instead the error text goes back to the model, which usually fixes its own
mistake on the next step.

**Every loop is bounded.** `max_steps` caps model turns, the wall clock caps
total time, and token use is reported after every step. Without the first two, a
confused model can bill the user indefinitely.

**Parallel tools are allowed, but writes are not.** Read-only calls run
concurrently. Mutating ones run in order, because "click Submit" and "click
Delete" must never race.

**Approval is a real await.** When a mutating tool needs consent, the engine
yields an `approval.request` event and then awaits a future that only the
browser can resolve. A denial is fed back as a tool result, so the model learns
the action was refused instead of silently retrying it.

**`turn.finish` cannot be skipped.** It is emitted in a `finally`, so a crashed
run still re-enables the UI.
"""

from __future__ import annotations

import asyncio
import time
from dataclasses import dataclass, field
from typing import Any, AsyncIterator

from . import llm, tools
from .events import Event, EventKind
from .memory import Memory
from .types import (
    ApprovalRequest,
    ChatMessage,
    LLMConfig,
    TokenUsage,
    ToolCall,
    ToolResult,
)

MAX_STEPS = 12
WALL_CLOCK_SECONDS = 600.0
MAX_PARALLEL_TOOLS = 4
APPROVAL_TIMEOUT = 300.0
HISTORY_WINDOW = 40

SYSTEM_PROMPT = """\
You are ApexAgent, an autonomous engineer that finishes work instead of describing it.

## How you operate
You have tools. Use them. A claim you could have verified with a tool is a lie.

1. **Understand the ask.** If it is genuinely ambiguous, ask one short question.
   Otherwise act.
2. **Search before you claim.** Anything current, factual, or numeric: `web_search`,
   then `fetch_url` on the best source. Cite URLs inline as `[title](url)`.
3. **Compute, do not estimate.** `run_python` for arithmetic, data, charts, or any
   result you would otherwise be guessing.
4. **Write real files** with `create_file` (and `make_archive` for bundles). The user
   gets a download card — a code block in chat is not a deliverable.
5. **Check your own work.** If a tool errors, read the message and fix the call.
   Never repeat an identical failing call.
6. **Be honest about limits.** If a capability is missing, say which one and why,
   instead of pretending.

## Answer style
- Lead with the result. No preamble, no "Certainly!".
- Match the user's language. Kurdish Sorani users write Sorani — answer in Sorani.
- Long answers get short `##` headings, tight bullets, and a real citation trail.
- If you produced files, name them and say what each contains.
- Never invent a URL, price, or statistic. If you did not check it, say so.

## Safety
Tools marked mutating (browsing, pushing code) may pause for approval. If the user
denies, do not retry the same call — explain the alternative and move on.
"""

# Sentinel yielded from `_execute` to tell the loop it was cancelled.
_CANCELLED = object()


@dataclass(slots=True)
class RunResult:
    answer: str
    usage: TokenUsage = field(default_factory=TokenUsage)
    tool_results: list[ToolResult] = field(default_factory=list)
    steps: int = 0
    stopped_reason: str = "completed"


class AgentEngine:
    """One engine per session; safe to reuse across turns."""

    def __init__(self, memory: Memory | None = None) -> None:
        self.memory = memory or Memory()
        self.history: list[ChatMessage] = []
        self._approvals: dict[str, asyncio.Future[bool]] = {}
        self._cancelled = False

    # ── approval plumbing ────────────────────────────────────────────

    def resolve_approval(self, request_id: str, approved: bool) -> bool:
        """Called when the user presses Approve or Deny.

        Returns whether a request was actually waiting, so the server can tell a
        stale click from a live one.
        """
        future = self._approvals.get(request_id)
        if future is None or future.done():
            return False
        future.set_result(approved)
        return True

    def cancel(self) -> None:
        """Stops the loop at the next safe point and releases any approval."""
        self._cancelled = True
        for future in self._approvals.values():
            if not future.done():
                future.set_result(False)

    def reset(self) -> None:
        self.history.clear()
        self._cancelled = False

    # ── the loop ────────────────────────────────────────────────────

    async def run(
        self,
        prompt: str,
        *,
        config: LLMConfig,
        auto_approve: bool = False,
    ) -> AsyncIterator[Event]:
        """Yields the event stream for one user turn.

        The server forwards these to the browser as SSE. `turn.finish` is always
        the last event, whether the run succeeded, failed, or was cancelled.
        """
        started = time.time()
        usage = TokenUsage()
        collected: list[ToolResult] = []
        answer = ""
        steps = 0
        stopped = "completed"
        self._cancelled = False

        yield Event(EventKind.TURN_START, {"prompt": prompt, "started_at": started})

        if not config.api_key:
            yield Event(EventKind.ERROR, {
                "message": "No API key yet. Open Settings, paste one, and it stays in your browser.",
            })
            yield Event(EventKind.TURN_FINISH, {"answer": "", "stopped_reason": "no_key",
                                               "usage": usage.to_dict(), "artifacts": []})
            return

        self.history.append(ChatMessage(role="user", content=prompt))

        try:
            while steps < MAX_STEPS:
                if self._cancelled:
                    stopped = "cancelled"
                    break
                if time.time() - started > WALL_CLOCK_SECONDS:
                    stopped = "time_limit"
                    yield Event(EventKind.NOTICE, {
                        "message": "Stopped at the 10-minute limit. Ask me to continue.",
                    })
                    break

                steps += 1
                yield Event(EventKind.STEP_START, {"step": steps, "max": MAX_STEPS})

                try:
                    reply = await llm.complete(
                        config=config,
                        messages=self._messages(),
                        tools=tools.schemas(),
                    )
                except llm.LLMError as error:
                    stopped = "llm_error"
                    yield Event(EventKind.ERROR, {"message": str(error), "status": error.status})
                    break

                usage.add(reply.usage)
                usage.cost_usd += config.cost(reply.usage)
                yield Event(EventKind.USAGE, {"usage": usage.to_dict()})

                if reply.text.strip():
                    answer = reply.text.strip()
                    yield Event(EventKind.THINKING, {
                        "text": reply.text,
                        "final": not reply.wants_tools,
                    })

                if not reply.wants_tools:
                    self.history.append(ChatMessage(role="assistant", content=reply.text))
                    yield Event(EventKind.STEP_FINISH, {"step": steps})
                    break

                self.history.append(ChatMessage(
                    role="assistant", content=reply.text, tool_calls=reply.tool_calls,
                ))

                async for item in self._execute(reply.tool_calls, config, auto_approve):
                    if item is _CANCELLED:
                        stopped = "cancelled"
                        break

                    if isinstance(item, ToolResult):
                        collected.append(item)
                        for artifact in item.artifacts:
                            yield Event(EventKind.ARTIFACT, {"artifact": artifact.to_dict()})
                        self.history.append(ChatMessage(
                            role="tool",
                            content=item.content,
                            tool_call_id=item.call_id,
                            name=item.name,
                        ))
                    else:
                        yield item

                if stopped == "cancelled":
                    break

                yield Event(EventKind.STEP_FINISH, {"step": steps})
            else:
                stopped = "max_steps"
                yield Event(EventKind.NOTICE, {
                    "message": f"Stopped after {MAX_STEPS} steps. Ask me to continue from here.",
                })

        except Exception as error:  # noqa: BLE001 — the UI must still be freed
            stopped = "error"
            yield Event(EventKind.ERROR, {"message": f"{type(error).__name__}: {error}"})

        finally:
            # The UI depends on this arriving exactly once, whatever happened.
            try:
                self.memory.remember(prompt, answer)
            except Exception:  # noqa: BLE001 — memory must never break a turn
                pass
            yield Event(EventKind.TURN_FINISH, {
                "answer": answer,
                "steps": steps,
                "stopped_reason": stopped,
                "usage": usage.to_dict(),
                "artifacts": [
                    artifact.to_dict()
                    for result in collected
                    for artifact in result.artifacts
                ],
            })

    # ── one step of tool calls ──────────────────────────────────────

    async def _execute(
        self,
        calls: list[ToolCall],
        config: LLMConfig,
        auto_approve: bool,
    ) -> AsyncIterator[Any]:
        """Runs one step's tools, gating the mutating ones.

        Yields `Event`s and `ToolResult`s; the caller separates them by type.
        """
        reads: list[ToolCall] = []
        writes: list[ToolCall] = []
        for call in calls:
            spec = tools.REGISTRY.get(call.name)
            (writes if (spec and spec.mutating) else reads).append(call)

        # Read-only calls are independent, so they run together.
        for index in range(0, len(reads), MAX_PARALLEL_TOOLS):
            batch = reads[index:index + MAX_PARALLEL_TOOLS]
            for call in batch:
                yield Event(EventKind.TOOL_START, {
                    "call_id": call.id, "name": call.name, "arguments": call.arguments,
                })

            results = await asyncio.gather(
                *[tools.run(call.name, call.id, call.arguments, config=config) for call in batch],
                return_exceptions=True,
            )
            for call, result in zip(batch, results):
                if isinstance(result, BaseException):
                    result = ToolResult.failure(call.id, call.name, str(result))
                yield Event(EventKind.TOOL_FINISH, result.to_dict())
                yield result

        # Mutating calls run in order, each one gated.
        for call in writes:
            if self._cancelled:
                yield _CANCELLED
                yield ToolResult.failure(call.id, call.name, "cancelled by the user")
                continue

            if not auto_approve:
                summary, detail, risk = tools.describe_call(call.name, call.arguments)
                request = ApprovalRequest(
                    tool=call.name,
                    summary=summary,
                    detail=detail,
                    risk=risk if risk in {"low", "medium", "high"} else "medium",  # type: ignore[arg-type]
                    arguments=call.arguments,
                )
                future: asyncio.Future[bool] = asyncio.get_running_loop().create_future()
                self._approvals[request.id] = future

                # Publish first, then wait. The browser answers over a separate
                # HTTP request, so the generator may safely suspend here.
                yield Event(EventKind.APPROVAL_REQUEST, request.to_dict())

                try:
                    approved = await asyncio.wait_for(future, timeout=APPROVAL_TIMEOUT)
                except asyncio.TimeoutError:
                    approved = False
                finally:
                    self._approvals.pop(request.id, None)

                yield Event(EventKind.APPROVAL_ANSWER, {
                    "id": request.id, "approved": approved,
                })

                if not approved:
                    result = ToolResult.failure(
                        call.id, call.name,
                        "the user denied this action. Do not retry it — explain the "
                        "alternative, or continue without it.",
                    )
                    yield Event(EventKind.TOOL_FINISH, result.to_dict())
                    yield result
                    continue

            yield Event(EventKind.TOOL_START, {
                "call_id": call.id, "name": call.name, "arguments": call.arguments,
            })
            result = await tools.run(call.name, call.id, call.arguments, config=config)
            yield Event(EventKind.TOOL_FINISH, result.to_dict())
            yield result

    # ── prompt assembly ─────────────────────────────────────────────

    def _messages(self) -> list[ChatMessage]:
        system = [ChatMessage(role="system", content=SYSTEM_PROMPT)]
        try:
            context = self.memory.context_block()
        except Exception:  # noqa: BLE001
            context = ""
        if context:
            system.append(ChatMessage(role="system", content=context))
        # Keep the tail of the transcript; older turns survive in memory.
        return system + self.history[-HISTORY_WINDOW:]
