# Tool reference

Eight tools. Every one degrades gracefully when its key is missing: the model
receives a specific, actionable message rather than a generic failure.

---

## `web_search_deep`

Searches the live web and returns **extracted page content**, not just snippets,
plus a citation list the model is instructed to reuse verbatim.

| Provider order | Needs | Notes |
|---|---|---|
| Self-hosted `/tools/search` | backend URL + token | Tavily/Serper/DDG inside your server |
| Tavily | `TAVILY_API_KEY` | raw content, best coverage |
| Exa | `EXA_API_KEY` | neural search, good for concepts |
| Serper | `SERPER_API_KEY` | Google results + optional extraction |
| Gemini grounding | Gemini key | model-grounded answers with sources |
| DuckDuckGo HTML | none | last resort, no key required |

Arguments: `query`, `depth` (`quick`/`standard`/`advanced`), `max_results`,
`recency_days`, `include_domains`, `exclude_domains`.

Risk: `.safe`. Concurrency-safe.

---

## `browser_automate`

A real Chromium session — navigate, click, type, select, scroll, hover, press,
back. Each response returns `url`, `title`, `text`, a numbered **element map**
(≤60 interactive nodes with ready-to-use selectors) and a screenshot streamed into
the Live Browser tab.

Arguments: `start_url`, `actions[]`, `session_id`, `viewport`, `submit`.

Typical loop:

```
navigate("https://example.com/pricing")
→ {url, title, text, elements:[{index:0, tag:"a", label:"Sign in", selector:"a#signin"}, …]}
click(elements[0].selector)
→ refreshed element map
```

Submit / login / checkout requires approval (`.external`), even though reading is
not. Screenshots arrive through `ToolContext.emit(.browserFrame(...))` and never
enter the model's context — only the text and the element map do.

Risk: `.external` for submits, `.safe` otherwise. **Not** concurrency-safe.

---

## `execute_code`

Python, Node or Bash with stdout, stderr, exit code, duration and downloadable
artifacts.

| Backend | Isolation |
|---|---|
| E2B | microVM (recommended) |
| Self-hosted | container + rlimits (see `docs/SECURITY.md`) |
| Local interpreter | 20 s, no network, on-device — a *fallback*, not a sandbox |

Packages: `pip install` and `npm install` work in E2B and in the container.
Artifacts written to the working directory are copied into the File Vault before
the sandbox is torn down.

Risk: `.elevated`. Concurrency-safe.

---

## `analyze_media_batch`

The 30 / 15 / 10 pipeline. Arguments: `prompt`, `attachment_ids[]`, `detail`.

| Stage | What happens |
|---|---|
| validate | rejects > 30 images / 15 videos / 10 files and names the ids it did accept |
| images | thumbnail at 1568 px, tall images tiled, one at a time |
| videos | Gemini File API resumable upload (2 GB/file) → poll to `ACTIVE` → full-video understanding |
| videos (no Gemini) | keyframes via `AVAssetImageGenerator` + Whisper/`AVSpeech` transcript |
| documents | PDFKit / Pandoc server-side / ZIP central directory — constant memory |
| reduce | observations merged in groups of ≤6, then summarised |

Risk: `.elevated` (cost). Not concurrency-safe (memory budget).

---

## `create_file`

Generates PDF, DOCX, XLSX, PPTX, ZIP, HTML, Markdown, CSV, JSON, or a multi-file
code project. Results appear as QuickLook-able, shareable cards in *Files*.

XLSX extras: `## Sheet: Name` selects a sheet, numbers stay numeric, `=FORMULA`
becomes a live `<f>` element, the header row is styled and frozen.

Multi-file projects use one wire format:

```
<<<FILE: Sources/App.swift>>>
import SwiftUI
<<<END>>>
```

Risk: `.elevated`. Concurrency-safe.

---

## `github_ipa_factory`

The full loop, using the Git Data API so N files become **one commit**:

1. `inspect` the repo (default branch, workflow presence, recent runs)
2. `commit_files` — blob → tree (`base_tree`) → commit → update ref
3. inject `.github/workflows/build-ipa.yml` (from `IPAWorkflowTemplate`)
4. `dispatch` the workflow
5. `poll` the run, streaming status into the Live Terminal tab
6. download the `.ipa` artifact, unzip in-house, and file it in the Vault

Required PAT scopes: **Contents R/W**, **Actions R/W**, **Workflows R/W**.

Risk: `.external`, escalating to `.destructive` for `main`.

---

## `memory_store` / `recall_memory`

Long-term memory with keyword + hashed-vector recall (256 dims, FNV-1a, L2
normalised, computed on device — no embedding API).

`memory_store` refuses to persist anything that looks like a credential and explains
why. `recall_memory` supports `query`, `kind` (`preference`/`fact`/`task`/`note`),
`limit`.

Risk: `.safe`. Concurrency-safe.
