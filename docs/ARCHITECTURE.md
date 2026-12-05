# Architecture

ApexAgent is a native iOS client with a pluggable execution engine. The design
goal is a system that *acts* — dozens of tool calls, media batches, long builds —
without ever holding more than a few megabytes of media in RAM, and without
letting a language model take an irreversible action unattended.

---

## Layer map

```
┌──────────────────────────────────────────────────────────────────────────┐
│ Presentation            Features/{Chat,Workspace,Vault,Settings,Approval}│
│                         RootView (TabView ⇄ NavigationSplitView)         │
├──────────────────────────────────────────────────────────────────────────┤
│ State                   AppContainer · AppSettings · AgentEngine (@Observable)
│                         SwiftData: Conversation, StoredMessage, Artifact… │
├──────────────────────────────────────────────────────────────────────────┤
│ Orchestration           AgentEngine (plan → act → observe → reflect)      │
│                         ApprovalGate · ToolRegistry · ModelRouter         │
├──────────────────────────────────────────────────────────────────────────┤
│ Capabilities            Agent/Tools/* · FileFactory · Media/* · GitHub/*  │
├──────────────────────────────────────────────────────────────────────────┤
│ Transport               Core/Net/HTTPStreaming (SSE) · SelfHostedClient   │
│                         Core/LLM/{Anthropic,OpenAICompatible,Gemini}      │
└──────────────────────────────────────────────────────────────────────────┘
```

Dependencies only ever point **downwards**. A view never imports a tool; a tool
never imports a view. The only upward channel is `ToolContext.emit`, which pushes
`LiveUpdate` values into the engine, which the workspace tabs observe.

---

## Why these choices

### No third-party packages

SSE parsing, OOXML generation, ZIP/deflate with CRC-32, PDF layout, Markdown
parsing and token estimation are all implemented in-tree. That means:

* the build has no resolution step that can break the day a dependency is yanked;
* the `.ipa` has no embedded frameworks to sign or strip;
* the whole binary is auditable.

The cost is code volume, which is why `tools/parse_swift.py` and
`tools/audit_swift.py` exist: the repo is checked structurally on every push.

### Actors where there is shared mutable state, `@MainActor` everywhere else

| Actor | Owns |
|---|---|
| `KeychainManager` | the in-memory secret cache in front of Security.framework |
| `FileFactory` | generated artifacts, PDF/DOCX/XLSX/PPTX writers |
| `GitHubIPAService` | repo inspection, commits, workflow dispatch and polling |
| `BrowserAutomationService` | the live browser session |
| `ToolRegistry` | the tool table |
| `ApprovalGate` | pending approval continuations |
| `SelfHostedClient` | resolved base URL + token (cached, `invalidate()`-able) |
| `MemoryStore` | SwiftData reads/writes for long-term memory |

`AgentEngine` is `@MainActor @Observable`, so SwiftUI never sees a torn state.
`AppSettings` is deliberately **not** `@MainActor` (it is `@unchecked Sendable`
and only touches `UserDefaults`), because the router and the engine read it from
background contexts on every turn. `tools/audit_swift.py` enforces that every
cross-actor access carries `await`.

### Streaming contract

`LLMClient.stream(_:)` returns `AsyncThrowingStream<LLMStreamEvent, Error>` with
three invariants the engine relies on:

1. `.toolCallStarted` always precedes the first `.toolCallArgumentsDelta` for
   that call;
2. `.completed` is emitted **exactly once** and is terminal;
3. provider-specific framing (OpenAI `data:` chunks, Anthropic `event:` blocks,
   Gemini `alt=sse`) is normalised by each client, never by the engine.

### Tool contract

```swift
protocol AgentTool: Sendable {
    var name: String { get }
    var description: String { get }
    var parametersJSON: String { get }
    var risk: ToolRisk { get }
    var isConcurrencySafe: Bool { get }
    func approvalRequest(for call: ToolCall) -> ApprovalRequest?
    func execute(call: ToolCall, context: ToolContext) async -> ToolResult
}
```

* `execute` must not throw for expected failures — it returns
  `ToolResult.failure(...)` so the model can read the error and change approach.
* `approvalRequest(for:)` inspects the **arguments**, not just the tool, so
  `github_ipa_factory` can commit to `feature/x` unattended while stopping for a
  push to `main`.
* `isConcurrencySafe` is `false` for anything stateful (browser, GitHub); the
  engine then runs those serially while the rest go through a `TaskGroup`.

### The approval gate is structural

`ApprovalGate` suspends on a checked continuation keyed by request id. The engine
awaits it *inside* the dispatch path, before `execute` is called. A model cannot
route around it because the tool is never invoked until the continuation resumes.
Cancelling a run cancels all pending continuations with a denial.

---

## The run lifecycle

```
start(prompt:attachments:history:conversationID:)
  │
  ├─ reset()                                 state = .idle
  ├─ ToolRegistry.makeDefault(...)           build tools
  ├─ LLMClientFactory.make(provider:)        resolve the client
  ├─ makePlan(...)                           non-streaming JSON plan
  │                                          → AgentPlan { title, risk, steps }
  └─ loop (max 18 iterations)
       ├─ stream turn                          .textDelta / .thinkingDelta
       ├─ decode tool calls                    ToolCall[]
       ├─ for each call:
       │    ├─ approvalRequest? → gate.wait()  state = .awaitingApproval
       │    ├─ execute (parallel or serial)    state = .running(iteration:)
       │    ├─ advancePlan(forTool:succeeded:) mark step done, activate next
       │    └─ publishSnapshot()               app group → widget
       ├─ append tool results                  role: .tool
       ├─ onSpend(...)                         SpendLedger
       └─ compression when > ~120k tokens      map-reduce old turns
  │
  ├─ commitConversation(...)   SwiftData: conversation + artifacts
  ├─ RunSnapshot.clear()/publish()
  └─ NotificationCenter .apexRunFinished → widgets reload
```

`resumeIfInterrupted()` covers the suspended-mid-run case: if the app group still
holds an active snapshot when the background task fires, the state is cleared and
the user is told the run stopped rather than being shown a permanent spinner.

---

## Media pipeline memory budget

The requirement is 30 images + 15 videos + 10 files in one turn. The naive
implementation decodes everything and dies. The actual path:

| Step | Mechanism | Worst-case resident memory |
|---|---|---|
| Import | `loadTransferable` → file on disk | 0 (never a `Data`) |
| Stage | `FileManager.copyItem` into app-group cache | ~64 KB buffer |
| Probe | `AVURLAsset.load(.duration)`, `CGImageSource` properties | metadata only |
| Image | thumbnail at 1568 px, tall images tiled | ≈ 2 MB per image, one at a time |
| Video (Gemini) | resumable upload, 8 MB ranged chunks from file | 8 MB |
| Video (fallback) | `AVAssetImageGenerator` keyframes, one at a time | ≈ 1 MB |
| Reduce | groups of ≤6 observations per call | text only |

Concurrency is capped at 3 in flight (2 for video), so peak memory is a function
of the cap, not of the batch size.

---

## File generation

`FileFactory` writes real binary formats:

| Format | Implementation |
|---|---|
| PDF | Core Text pagination, measured line heights, shaded code panels, RTL base direction; WeasyPrint when a backend is configured |
| DOCX | WordprocessingML with styles, numbering and real `<w:tbl>` tables |
| XLSX | shared strings, typed numeric cells, live `=FORMULA`, frozen panes, autofilter |
| PPTX | 16:9 deck, master + layout + theme parts, one slide per `## heading` |
| ZIP | in-house deflate + CRC-32 + DOS timestamps (also used to package the OOXML) |

`tools/verify_ooxml.py` re-implements the emitted XML and runs it through
`python-docx`, `openpyxl` and `python-pptx` — so a change that would make Word
call the file corrupt fails CI instead of failing on a user's phone.

---

## App group contract

Three processes share one container (`group.com.apexagent.app`):

| Path | Writer | Reader |
|---|---|---|
| `Inbox/<id>.envelope.json` | Share Extension | app (`SharedBatchImporter`) |
| `Inbox/<id>/<file>` | Share Extension | app |
| `MediaCache/` | app + extension | app |
| `Artifacts/` | app | app, QuickLook, share sheet |
| `LiveState/run.json` | app | widget + Live Activity |

`Shared/` is compiled into all three targets and contains nothing but this
contract, the bidi primitives and haptics. `tools/audit_swift.py` fails the build
if an extension source ever references a type declared in `ApexAgent/`.
