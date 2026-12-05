# ApexAgent

**ئاژەنتێکی سەربەخۆی iOS بۆ کارەکانت — بە زمانی کوردی و ئینگلیزی.**
**→ [داگرتنی .ipa (v1.0.0)](https://github.com/jsjsnsnshsjsjsn/konkan-proxy/releases/download/ipa-latest/ApexAgent-unsigned.ipa)** · [ڕێبەری کوردی (Sorani)](docs/README.ckb.md)

> فایلی ئامادە: **[ApexAgent-unsigned.ipa](https://github.com/jsjsnsnshsjsjsn/konkan-proxy/releases/download/ipa-latest/ApexAgent-unsigned.ipa)** — ١.٥ مێگابایت، بێ‌واژوو (بۆ TrollStore / AltStore / Sideloadly).
> هەموو build ـێک خۆکار نوێ دەکرێتەوە: [releases/tag/ipa-latest](https://github.com/jsjsnsnshsjsjsn/konkan-proxy/releases/tag/ipa-latest)


An autonomous, Bring-Your-Own-Key execution agent for **iPhone and iPad**, built with Swift 6, SwiftUI and SwiftData, shipped as a sideloadable `.ipa`.

ApexAgent does not just answer — it *executes*: it searches the live web, drives a real browser, runs Python/Node/Bash in a sandbox, analyses up to **30 images + 15 videos + 10 documents** in one memory-safe batch, generates real **PDF / DOCX / XLSX / PPTX / ZIP** files, and builds **unsigned `.ipa` artifacts** through GitHub Actions.

---

## Table of contents

1. [What is in this repository](#1-what-is-in-this-repository)
2. [Architecture](#2-architecture)
3. [Quick start](#3-quick-start)
4. [Build the `.ipa`](#4-build-the-ipa)
5. [Sideloading](#5-sideloading)
6. [Configuration (BYOK)](#6-configuration-byok)
7. [The agent loop](#7-the-agent-loop)
8. [The 30/15/10 media pipeline](#8-the-301510-media-pipeline)
9. [File factory](#9-file-factory)
10. [Security model](#10-security-model)
11. [Bilingual / RTL engineering](#11-bilingual--rtl-engineering)
12. [Verification](#12-verification)
13. [Project layout](#13-project-layout)
14. [Troubleshooting](#14-troubleshooting)

---

## 1. What is in this repository

| Path | Contents |
|---|---|
| `ApexAgent/` | The iOS app target (SwiftUI + SwiftData + Actors) |
| `ApexAgentShare/` | Share Extension — 30 images / 15 videos / 10 files |
| `ApexAgentWidget/` | Live Activity + home-screen status widget |
| `Shared/` | Code compiled into all three targets (app-group contract, tokens) |
| `backend/` | Optional self-hosted FastAPI execution engine + `Dockerfile` |
| `project.yml` | XcodeGen spec — source of truth for the Xcode project |
| `ApexAgentTests/` | Unit tests for the pure logic (bidi, markdown, ZIP, planning, cost) |
| `docs/` | `README.ckb.md` (کوردی) · ARCHITECTURE · SECURITY · TOOLS · BUILD_IPA · KURDISH_UI |
| `.github/workflows/build-ipa.yml` | macOS CI that produces the unsigned `.ipa` |
| `tools/parse_swift.py` | Parses every source with tree-sitter-swift (syntax gate) |
| `tools/audit_swift.py` | Cross-file consistency: members, protocol conformance, L10n keys |
| `tools/verify_ooxml.py` | Proves the Office writers emit valid OOXML |
| `tools/make_app_icon.py` | Regenerates the 1024² app icon with zero dependencies |
| `deploy/ipa-shim.py` | Packages **and verifies** the unsigned `.ipa` |
| `scripts/bootstrap.sh` | One command: generate the project + open Xcode |

The app is **dependency-free**: no SwiftPM packages, no CocoaPods. Everything — SSE streaming, OOXML generation, ZIP, CRC-32, tokenisation — is implemented in-tree so the build is reproducible and App Store review has nothing to flag.

---

## 2. Architecture

```
                    ┌─────────────────────────────────────────────┐
                    │            ApexAgent (SwiftUI)              │
                    │                                             │
   Photos / Files ──▶  Share Extension ──▶ App Group Inbox         │
                    │        │                    │               │
                    │        ▼                    ▼               │
                    │  BatchMediaProcessor    ChatView            │
                    │   (30/15/10, bounded)     │                 │
                    │        │                  ▼                 │
                    │        │            AgentEngine ◀── SwiftData│
                    │        │            (plan + ReAct)          │
                    │        │                  │                 │
                    │        │        ┌─────────┴──────────┐      │
                    │        │        ▼                    ▼      │
                    │        │   ApprovalGate        ToolRegistry│
                    │        │   (human in the loop)    │        │
                    └────────┼───────────────────────────┼────────┘
                             │                           │
              ┌──────────────┴───────────┐   ┌───────────┴────────────┐
              ▼                          ▼   ▼                        ▼
      LLM providers            Direct tool APIs          Self-hosted backend
   Anthropic / OpenAI          Tavily · Exa · Serper      FastAPI + Playwright
   Gemini / DeepSeek           E2B · Browserbase          + FFmpeg + Pandoc
   Custom OpenAI-compatible    GitHub REST                + WeasyPrint
```

**Design rules enforced throughout**

* **Single writer.** The transcript is mutated only inside the run task.
* **Bounded memory.** Nothing larger than a thumbnail is ever held in RAM; uploads stream from disk.
* **Events, not callbacks.** `AgentEngine` publishes state; views observe it. No UI object is touched from a tool.
* **Every failure is data.** Tool errors go back to the model as text so it can self-correct.
* **Human gate is structural**, not advisory: it lives in the tool dispatch path, so a model cannot bypass it.

---

## 3. Quick start

Requirements: macOS 14+, **Xcode 16+**, iOS 17+ device. `project.yml` is the source of truth; `scripts/bootstrap.sh` installs XcodeGen if needed and generates `ApexAgent.xcodeproj`.

```bash
git clone <your-fork> ApexAgent && cd ApexAgent
./scripts/bootstrap.sh          # generates the project if needed, then opens Xcode
```

Then in Xcode:

1. Select the **ApexAgent** target → *Signing & Capabilities* → choose your Team.
2. Repeat for **ApexAgentShare** and **ApexAgentWidget** (same Team).
3. Confirm all three targets list the App Group `group.com.apexagent.app`
   (already in the entitlements files; Xcode only needs to see your team).
4. Pick your device or simulator → **Run**.

> The app launches into a Kurdish (Sorani RTL) interface. Switch to English any time in *Settings → Language*. The toggle flips the whole layout direction live.

---

## 4. Build the `.ipa`

### Option A — GitHub Actions (recommended, no Mac required after setup)

```bash
# 1. Create a repository and push this project
gh repo create ApexAgent --private --source=. --push

# 2. The workflow is already at .github/workflows/build-ipa.yml
# 3. Run it (it also runs on every push to main)
gh workflow run build-ipa.yml
gh run watch
gh run download --name ApexAgent-unsigned-ipa
```

The artifact `ApexAgent-unsigned-ipa.zip` contains `ApexAgent-unsigned.ipa`.

The workflow has three jobs:

| Job | Runner | What it does |
|---|---|---|
| `preflight` | ubuntu | Parses every Swift file, checks cross-file consistency, validates the OOXML writers. Fails in ~30 s instead of burning a macOS runner. |
| `unsigned-ipa` | macos-15 | Installs XcodeGen, generates the project, archives for `generic/platform=iOS` with `CODE_SIGNING_ALLOWED=NO`, then runs `deploy/ipa-shim.py` to package **and verify** the `.ipa`. |
| `signed-ipa` | macos-15 | Only when `vars.ENABLE_SIGNED_BUILD=true`; imports your `.p12` + profile and exports an ad-hoc build. |

The packager (`deploy/ipa-shim.py`) is what makes the artifact actually installable: it normalises every `Info.plist` from binary to XML, restores execute bits on the Mach-O binaries, keeps only `Payload/` at the archive root, and writes a deterministic ZIP. It then re-opens the archive and asserts the layout, so a structurally broken `.ipa` can never reach you.

### Option B — on your Mac

```bash
# 1. Generate the project
xcodegen generate --spec project.yml

# 2. Unsigned archive (works without an Apple Developer account)
xcodebuild -project ApexAgent.xcodeproj -scheme ApexAgent \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -archivePath build/App.xcarchive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" archive

# 3. Package + verify (normalises plists, fixes execute bits, checks layout)
APP=$(find build/App.xcarchive/Products/Applications -maxdepth 1 -name '*.app' | head -n1)
python3 deploy/ipa-shim.py --app "$APP" --out dist/ApexAgent-unsigned.ipa
```

### Option C — signed build (own team)

Set the repository variable `ENABLE_SIGNED_BUILD=true` and add these secrets:

| Secret | Meaning |
|---|---|
| `BUILD_CERTIFICATE_BASE64` | `base64 -i Certificates.p12` |
| `P12_PASSWORD` | password of the `.p12` |
| `PROVISIONING_PROFILE_BASE64` | `base64 -i profile.mobileprovision` |
| `TEAM_ID` | 10-character Apple team id |
| `KEYCHAIN_PASSWORD` | any random string |

The `signed-ipa` job then produces an ad-hoc export alongside the unsigned one.

---

## 5. Sideloading

| Method | Account needed | Notes |
|---|---|---|
| **TrollStore** | none | Unsigned `.ipa` installs directly on supported iOS versions (CoreTrust bug). No resign, no 7-day expiry. |
| **AltStore / SideStash** | free Apple ID | Resigns every 7 days automatically. |
| **Sideloadly** | free Apple ID | USB install from a Mac/PC, 3-app limit. |
| **ESign / Feather** | free Apple ID (on-device cert) | Fully on-device signing. |

> Free-Apple-ID sideloading cannot use **Push Notifications** or **Live Activities** reliably; local notifications and background URLSession still work. A paid team removes those limits.

---

## 6. Configuration (BYOK)

Everything is optional — the agent degrades gracefully and tells you what is missing.

### AI providers — *Settings → AI Providers*

| Provider | Key format | Notes |
|---|---|---|
| Anthropic Claude | `sk-ant-…` | Default. Best tool-calling discipline. |
| OpenAI | `sk-…` | GPT-5 family, PDF input supported. |
| Google Gemini | `AIza…` | Required for >20 MB video (File API, 2 GB/file). |
| DeepSeek | `sk-…` | Cheapest reasoning; OpenAI-compatible. |
| Custom | any | Any OpenAI-compatible base URL (OpenRouter, Groq, vLLM, LM Studio…). |

Keys are written with `SecItemAdd` to the Keychain, `kSecAttrAccessibleAfterFirstUnlock`, never synced, never logged. "Save & verify" performs a real 8-token round trip before you leave the screen.

### Tools — *Settings → Tools*

| Key | Unlocks |
|---|---|
| GitHub PAT (fine-grained) | repo inspection, atomic commits, PRs, `.ipa` builds. Scopes: **Contents R/W, Actions R/W, Workflows R/W** |
| Tavily / Serper / Exa | `web_search_deep` with extracted page content |
| E2B | `execute_code` in a real Linux sandbox |
| Browserbase (+ project id) | `browser_automate` with live viewport screenshots |
| Gemini | video upload path for the media batch |

Naming mismatch between a model id in Settings and what your key actually has access to is the most common first-run error — use the model chips under *Model Router* to pick an id your key supports. The router also auto-falls back to a known-good id once.

### Self-hosted backend — *Settings → Self-Hosted Backend*

```bash
cd backend
export APEX_TOKEN="$(openssl rand -hex 24)"
docker compose up --build           # or: docker build -t apex-backend . && docker run -p 8000:8000 -e APEX_TOKEN=$APEX_TOKEN apex-backend
```

Then paste `https://your-host` and the token into Settings. When enabled, search, sandbox, browser, document extraction and media probing all route through your server first; direct APIs remain the fallback.

Deploy targets that work out of the box: Fly.io, Render, Railway, Google Cloud Run (`--memory 2Gi --cpu 2 --timeout 900`), or any VPS with Docker.

---

## 7. The agent loop

`AgentEngine.swift` implements **Plan-and-Execute + ReAct**:

1. **Plan** — one non-streaming call returns strict JSON (`title`, `risk`, `steps[]`, `estimated_iterations`). A balanced-brace extractor tolerates prose around the JSON. If planning fails, a 3-step fallback keeps the run coherent.
2. **ReAct** — each iteration streams `textDelta` / `thinkingDelta` / `toolCall*` events. Tool calls are decoded, validated against the registry, and dispatched.
3. **Parallelism** — concurrency-safe tools (search, code, files, memory) run in a `TaskGroup`; stateful tools (browser, GitHub) run serially. Order of results is preserved so citations stay stable.
4. **Approval** — before dispatch, `tool.approvalRequest(for:)` inspects the *arguments*. Pushing to `main`, submitting a form, creating a public repo or running a paid build returns a request; the loop suspends on `ApprovalGate` until the user answers. Denials are fed back as text, never retried.
5. **Self-correction** — failures return `ERROR:` + `HINT:`; the engine appends an explicit "diagnose and change approach" system note.
6. **Compaction** — above ~120k estimated tokens, older turns are map-reduced into one briefing; images are dropped from ancient turns first.
7. **Limits** — `maxIterations` (default 18, configurable 3–40), one terminal event per run, cancellation propagates to the browser session and the gate.

Model routing is role-based: a heavy model plans, a fast model executes, a multimodal model reads media, and a cheap model compresses. Prices for the spend meter live in `ModelPricing` and are deliberately conservative.

---

## 8. The 30/15/10 media pipeline

`BatchMediaProcessor.swift` is where the "15 large videos" requirement is actually solved.

| Stage | Mechanism | Why it is memory-safe |
|---|---|---|
| Pick | `PhotosPickerItem.loadTransferable` → file, not `Data` | a 4 GB video never becomes a Swift `Data` |
| Stage | copy into app-group `MediaCache` via `copyItem` | kernel-level copy, no user-space buffer |
| Probe | `AVURLAsset.load(.duration)` + `CGImageSource` properties | metadata only, no decode |
| Video (preferred) | **Gemini File API** resumable upload in 8 MB ranged chunks | streamed from disk with `URLSession.upload(fromFile:)`; supports 2 GB/file |
| Video (fallback) | `AVAssetImageGenerator` keyframes + `AVSpeech`/Whisper transcript | one frame decoded at a time |
| Image | `CGImageSourceCreateThumbnailAtIndex` at 1568 px | never decodes the full 48 MP bitmap; tall screenshots are tiled |
| Document | Pandoc/pdftotext server-side, or on-device PDFKit/ZIP central-directory | constant memory for huge PDFs and multi-GB ZIPs |
| Summarise | **map** each item independently → **reduce** in groups of 6 | a 55-file batch never becomes one enormous prompt |
| Concurrency | waves of ≤3 in flight (2 for video) | peak RAM is predictable, not proportional to batch size |

The tool refuses to exceed 30/15/10 and tells the model exactly which ids to use instead.

---

## 9. File factory

`FileFactory` writes real binary formats — no placeholder text, no "TODO":

* **PDF** — Core Text pagination with measured heights (nothing is clipped), tables with wrapping cells, shaded code panels, footer page numbers, RTL base direction per paragraph. Uses server-side WeasyPrint when the backend is configured.
* **DOCX** — genuine WordprocessingML: styles, numbering definitions, real `<w:tbl>` tables, `w:i`/`w:b`/`w:shd` runs.
* **XLSX** — shared strings, typed numeric cells, **live formulas** (`=SUM(B2:B3)`), frozen header, autofilter, column widths, styled header row.
* **PPTX** — 16:9 deck, one slide per `## heading`, dark theme, master + layout + theme parts.
* **ZIP** — own deflate writer with CRC-32 and DOS timestamps; also used for DOCX/XLSX/PPTX packaging.
* **HTML / MD / CSV / JSON / code** — direct, with a self-contained print stylesheet.

Multi-file projects use the model-facing bundle format:

```
<<<FILE: Sources/App.swift>>>
import SwiftUI
<<<END>>>
```

which is parsed into a real archive tree.

---

## 10. Security model

| Risk | Mitigation |
|---|---|
| Credential leakage | Keychain only, `AfterFirstUnlock`, no iCloud sync, masked display, `MemoryTool` refuses to store anything matching a key pattern |
| Destructive actions | Structural approval gate on the dispatch path; risk classification per tool *and* per arguments |
| Prompt-injected tool use | The approval sheet shows the exact payload; denied actions are never retried |
| Sandbox escape | E2B (microVM) or the bundled container: non-root, `cap_drop: ALL`, `no-new-privileges`, read-only root, rlimits on CPU/AS/FSIZE/NPROC/core |
| Open backend abuse | The server **refuses to start** without `APEX_TOKEN` unless `APEX_ALLOW_INSECURE=1` |
| Path traversal | Artifact endpoint accepts flat names only; `../` is rejected and tested |
| Token exhaustion | Pre-flight estimator + monthly budget meter + hard iteration cap |

Data handling: no analytics, no third-party SDKs, no telemetry. Conversations and memories live in SwiftData inside the app group. The only outbound traffic is to the endpoints you configure.

---

## 11. Bilingual / RTL engineering

Kurdish Sorani (`ckb`) is a first-class UI language, not a translation layer.

* `BidiText` detects Arabic-script ranges and wraps LTR runs (URLs, paths, versions, `snake_case`, inline code) in Unicode isolates `U+2067 … U+2069`.
* Code blocks, tables and inline code are forced `.environment(\.layoutDirection, .leftToRight)` — a Swift listing inside a Kurdish paragraph never mirrors.
* The composer flips direction **live** while typing either script.
* PDF paragraphs get `baseWritingDirection = .rightToLeft`, so justification is correct rather than "reversed but readable".
* Widget and Share Extension share the same tokens, so the RTL experience does not break at the edges of the app.

---

## 12. Verification

What is checked in this repository (and how to re-run it):

```bash
python -m venv .venv && .venv/bin/pip install \
  tree_sitter tree_sitter_swift python-docx openpyxl python-pptx

# 1 · Every Swift file parses (tree-sitter, same grammar as the CI preflight)
.venv/bin/python tools/parse_swift.py
# PASS — all 66 Swift files parse cleanly

# 2 · Cross-file consistency: every Type.member reference resolves, every
#     AgentTool/LLMClient conformer implements its requirements, every L10n key
#     used by a view exists, no TODO placeholders, no app-only frameworks in
#     extension targets
.venv/bin/python tools/audit_swift.py --verbose
# PASS

# 3 · Office writers produce files real Office parsers accept
.venv/bin/python tools/verify_ooxml.py
# ✓ DOCX · ✓ XLSX (formula =SUM(B2:B3)) · ✓ PPTX

# 4 · Backend: auth, sandbox, artifacts, traversal, extraction, PDF, search
cd backend
.venv/bin/pip install -r requirements.txt pytest
APEX_TOKEN=test-token .venv/bin/python -m pytest tests -q
# 9 passed

# 5 · .ipa layout (works on any OS, no Xcode needed)
python3 deploy/ipa-shim.py --verify some/ApexAgent-unsigned.ipa

# 6 · Swift project generation (macOS)
brew install xcodegen && xcodegen generate
```

> The sandbox this project was authored in has no Swift toolchain, so `swift build` was never possible there. Instead every file is parsed by a real Swift grammar and cross-checked structurally; the first genuine compile happens on your Mac or in the `unsigned-ipa` CI job.

---

## 13. Project layout

```
ApexAgent/
├── ApexAgent/
│   ├── App/            ApexAgentApp · RootView · AppContainer · L10n · Importer
│   ├── Core/           Theme · BidiText · Keychain · AppSettings
│   │   ├── LLM/        LLMTypes · Anthropic · OpenAI-compatible · Gemini · Router
│   │   └── Net/        HTTPStreaming (SSE) · SelfHostedClient · BackgroundUpload
│   ├── Agent/          AgentEngine · AgentTypes · AgentTool · ApprovalGate · Prompts
│   │   └── Tools/      WebSearch · Browser · CodeExecution · MediaBatch · FileFactory · GitHub · Memory
│   ├── Media/          BatchMediaProcessor · ImagePipeline · MediaProbe · Speech · MediaSupport
│   ├── FileFactory/    FileFactory · PDF/DOCX/XLSX/PPTX writers · ZIP · Markdown parser
│   ├── GitHub/         GitHubIPAService · IPAWorkflowTemplate
│   ├── Memory/         MemoryModels · MemoryStore
│   ├── Features/       Chat · Workspace · Vault · Settings · Approval
│   └── Resources/      Info.plist · entitlements · Assets
├── ApexAgentShare/     ShareViewController (UI + file staging)
├── ApexAgentWidget/    Live Activity + status widget
├── Shared/             SharedConstants · SharedBatchEnvelope · SharedUI
├── backend/            server.py · tools/ · Dockerfile · tests/
├── deploy/             ipa-shim.py (package + verify the unsigned .ipa)
├── tools/              parse_swift · audit_swift · verify_ooxml · make_app_icon
├── scripts/            bootstrap.sh
├── .github/workflows/  build-ipa.yml
└── project.yml
```

---

## 14. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `App Group group.com.apexagent.app is not available` | Select each target → *Signing & Capabilities* → add App Groups → tick the group. Reinstall. |
| `No API key configured` | Settings → AI Providers → paste key → **Save & verify**. |
| `Model “…” is not available on this key` | Use a model chip under *Model Router*, or set `OPENAI_MODEL`-style id your key supports. The router auto-falls back once. |
| Build fails in CI: *No scheme found* | Pass `scheme` input: `gh workflow run build-ipa.yml -f scheme=ApexAgent`. |
| Build fails: *No scheme found* | Re-run with the `scheme` input, or confirm `xcodegen generate` ran (the `.xcodeproj` is generated, not committed). |
| Build fails: *No .ipa artifact* | Read the `build-log` artifact; the packager aborts if the archive produced no `.app`. |
| Sideloaded app installs but won't launch | The bundle binary lost its execute bit or a plist stayed binary — `deploy/ipa-shim.py` fixes both; re-run it on your `.app`. |
| `execute_code` says no sandbox | Add an E2B key, or deploy `backend/` and set the URL in Settings. |
| Video batch falls back to keyframes | No Gemini key. Add one for full-video understanding (2 GB/file). |
| `.ipa` installs but crashes on launch | Bundle id / app group mismatch after renaming. Clean build folder and re-archive. |

---

## Documentation

| Document | Contents |
|---|---|
| [docs/README.ckb.md](docs/README.ckb.md) | ڕێبەری تەواو بە کوردی — دامەزراندن، کلیدەکان، کێشەکان |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Layer map, the run lifecycle, actor boundaries, media memory budget |
| [docs/TOOLS.md](docs/TOOLS.md) | Every tool's arguments, risk level and fallback chain |
| [docs/SECURITY.md](docs/SECURITY.md) | Keychain, approval gate, sandbox rlimits, prompt-injection defence |
| [docs/BUILD_IPA.md](docs/BUILD_IPA.md) | CI, local archive, sideloading matrix, verification |
| [docs/KURDISH_UI.md](docs/KURDISH_UI.md) | Bidi rules, isolates, why code stays LTR |

---

Built for iPhone and iPad · iOS 17+ · Swift 6 · MIT licensed (see `LICENSE`).
