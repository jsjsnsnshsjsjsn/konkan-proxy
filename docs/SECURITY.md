# Security model

The app executes code, drives browsers, and holds API keys that cost money. This
document states exactly what is trusted, what is not, and where the boundaries are.

---

## Secrets

| Property | Value |
|---|---|
| Storage | iOS Keychain, `kSecClassGenericPassword` |
| Service | `com.apexagent.secrets` |
| Account | `SecretKey.rawValue` (e.g. `llm.anthropic`, `tools.github`) |
| Accessibility | `kSecAttrAccessibleAfterFirstUnlock` — readable by a background upload after first unlock, never before |
| Sync | **disabled** (no `kSecAttrSynchronizable`) — keys stay on the device |
| Backup | excluded from iCloud backup |
| Display | `maskedValue(for:)` shows first/last 4 characters for keys, full text for URLs |
| Wipe | `wipeAll()` on sign-out; also deletes the in-memory cache |

Secrets are never written to `UserDefaults`, SwiftData, a log line, a crash
report, or a generated file. `MemoryTool` additionally refuses to store any text
matching a key pattern (`sk-…`, `ghp_…`, `AIza…`, private-key headers) and returns
an explanation to the model instead of an error.

The one plaintext copy in memory is the resolved value inside the actor's cache.
That cache is cleared on `wipeAll()` and never leaves the process.

---

## Human-in-the-loop

`ApprovalGate` is on the dispatch path, not in the UI:

```
model requests tool
   → tool.approvalRequest(for: call)      ← inspects arguments
   → non-nil? engine awaits gate.wait(id)
   → sheet shown (tool name, exact payload, risk)
   → approved → execute
   → denied / dismissed / cancelled → ToolResult.failure, never retried
```

Risk levels:

* `.safe` — read-only. Search, recall, inspect, screenshot.
* `.elevated` — spends money or writes locally. `create_file`, `execute_code`.
* `.external` — changes something outside the device. Commit to a *branch*,
  open a PR, create a private repo, submit a form.
* `.destructive` — irreversible or high blast radius. Push to `main`, delete a
  repository, force-archive a build.

Dismissing the sheet (swipe down, tap outside, `Esc`) counts as **deny**. A denied
action is recorded in the transcript as a refusal and the model is told, so it
does not retry the same call in the next iteration.

---

## Code execution

Three tiers, in preference order:

1. **E2B microVM** — real isolation, hardware virt. Files are downloaded from
   `/tmp` and `/home/user` (≤20 files, ≤200 MB each) into the app's `Artifacts/`
   directory *before* the sandbox is destroyed with `DELETE`.
2. **Self-hosted container** — see below.
3. **`LocalInterpreter`** — a 20-second, no-network last resort on-device. It is
   explicitly *not* described to the model as a sandbox.

### Self-hosted container hardening

`backend/docker-compose.yml`:

```yaml
security_opt: [no-new-privileges:true]
cap_drop: [ALL]
read_only: true
tmpfs: [/tmp: 2g]
user: 10001 (non-root)
```

The runner additionally applies, in the forked child:

| rlimit | Value |
|---|---|
| CPU | wall-clock timeout + 2 s |
| AS (address space) | 1 GB |
| FSIZE | 64 MB |
| NPROC | 64 |
| CORE | 0 |

Network is disabled by proxy env vars by default (`allow_network: false`).

**Threat model honesty:** this is defence-in-depth for a single-tenant personal
backend. It is not a multi-tenant security boundary. If you run untrusted code
from strangers, use E2B.

### Server authentication

`server.py` **exits at import time** if `APEX_TOKEN` is unset, unless
`APEX_ALLOW_INSECURE=1` is explicitly set. An unauthenticated endpoint that runs
arbitrary code is a hostile act against its own operator, so the failure mode is
"refuse to start", not "warn".

Every tool route is behind `Depends(require_token)`. The artifact endpoint accepts
flat filenames only — `../` is rejected and there is a test for it.

---

## Prompt injection

The agent reads untrusted text all day (web pages, documents, video transcripts,
GitHub issue bodies). Mitigations:

* Tool output is inserted as `role: .tool` content, never as instructions, and the
  system prompt states that page content is data.
* Any action with external effect still goes through the gate, and the sheet shows
  the **literal payload** — so a "please email this to attackers@evil" instruction
  hidden in a page becomes visible text in the approval sheet rather than a
  silent action.
* Browser form submission requires approval regardless of the model's confidence.
* `github_ipa_factory` refuses to push to `main` without explicit approval.
* Code execution never runs with the user's Keychain; sandboxes receive no secrets.

---

## Data handling

| Data | Where |
|---|---|
| Conversations, messages, artifacts index | SwiftData (app group), device-encrypted |
| Long-term memory | SwiftData + hashed 256-dim vectors, computed on device |
| Media | app-group cache, deleted after the run's retention window |
| Keys | Keychain only |

Outbound traffic goes **only** to endpoints you configure: your LLM provider, your
search provider, E2B/Browserbase, `api.github.com`, and your own backend. There is
no analytics SDK, no crash reporter, no telemetry, and nothing is proxied through
an ApexAgent-operated server.

---

## Sideloading considerations

A free-Apple-ID sideload is re-signed with a 7-day profile and cannot use Push
Notifications or Live Activities reliably. That is an Apple constraint, not an app
one. TrollStore (on supported iOS versions) installs the unsigned `.ipa` directly
with no expiry.

The unsigned `.ipa` contains no signature, so any installer can re-sign it. Treat
an `.ipa` from anyone other than your own CI build as untrusted — the workflow in
`.github/workflows/build-ipa.yml` builds from the commit you can read.
