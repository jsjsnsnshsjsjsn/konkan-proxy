"""
Playwright browser automation.

One persistent Chromium context per `session_id` so cookies, logins and scroll
position survive across tool calls. Every response carries:

  url, title, text, elements[], screenshot_b64, steps[]

`elements` is a numbered map of interactive nodes with selectors the model can
reuse verbatim, which removes most selector hallucination.
"""

from __future__ import annotations

import base64
import threading
import time
from typing import Any

_lock = threading.Lock()
_contexts: dict[str, dict[str, Any]] = {}
MAX_SESSIONS = 4
SESSION_TTL_SECONDS = 30 * 60

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0 Safari/537.36 ApexAgent/1.0"
)

ELEMENT_SCRIPT = """
() => {
  const nodes = Array.from(document.querySelectorAll(
    'a,button,input,textarea,select,[role=button],[role=link],[contenteditable=true]'
  ));
  return nodes.slice(0, 60).map((el, i) => {
    const label = (
      el.innerText || el.getAttribute('aria-label') || el.getAttribute('placeholder') ||
      el.value || el.name || ''
    ).trim().slice(0, 90);
    let selector = el.tagName.toLowerCase();
    if (el.id) selector += '#' + el.id;
    else if (el.name) selector += '[name="' + el.name + '"]';
    else if (el.getAttribute('aria-label')) selector += '[aria-label="' + el.getAttribute('aria-label') + '"]';
    else if (label) selector += ':has-text("' + label.replace(/"/g, '') + '")';
    return {
      index: i,
      tag: el.tagName.toLowerCase(),
      role: el.getAttribute('role'),
      label,
      selector,
      type: el.getAttribute('type'),
    };
  });
}
"""


def _launch(pw):  # noqa: ANN001
    return pw.chromium.launch(
        args=[
            "--no-sandbox",
            "--disable-dev-shm-usage",
            "--disable-gpu",
            "--disable-extensions",
            "--mute-audio",
        ]
    )


def _get_context(pw, session_id: str, viewport: dict[str, int]):  # noqa: ANN001
    now = time.time()
    with _lock:
        # Evict expired or excess sessions.
        for key in list(_contexts):
            entry = _contexts[key]
            if now - entry["touched"] > SESSION_TTL_SECONDS:
                try:
                    entry["browser"].close()
                except Exception:  # noqa: BLE001
                    pass
                _contexts.pop(key, None)
        while len(_contexts) >= MAX_SESSIONS:
            oldest = min(_contexts, key=lambda k: _contexts[k]["touched"])
            try:
                _contexts.pop(oldest)["browser"].close()
            except Exception:  # noqa: BLE001
                pass

        entry = _contexts.get(session_id)
        if entry:
            entry["touched"] = now
            return entry

        browser = _launch(pw)
        context = browser.new_context(
            viewport={"width": int(viewport.get("width", 1280)), "height": int(viewport.get("height", 900))},
            user_agent=USER_AGENT,
            ignore_https_errors=True,
        )
        page = context.new_page()
        page.set_default_timeout(30_000)
        entry = {
            "browser": browser,
            "context": context,
            "page": page,
            "created": now,
            "touched": now,
        }
        _contexts[session_id] = entry
        return entry


def run(actions: list[dict[str, Any]], session_id: str = "", viewport: dict[str, int] | None = None) -> dict[str, Any]:
    viewport = viewport or {"width": 1280, "height": 900}
    session_id = session_id or f"anon-{time.time():.0f}"

    try:
        from playwright.sync_api import sync_playwright
    except Exception as error:  # noqa: BLE001
        return {"ok": False, "error": f"Playwright unavailable: {error}", "url": "", "title": "", "text": ""}

    steps: list[dict[str, Any]] = []

    with sync_playwright() as pw:
        entry = _get_context(pw, session_id, viewport)
        page = entry["page"]

        for action in actions:
            kind = action.get("type", "")
            try:
                _perform(page, action)
                steps.append({"type": kind, "ok": True})
            except Exception as error:  # noqa: BLE001
                steps.append({"type": kind, "ok": False, "error": str(error)})

            # Refresh the element map after every state change.
            if kind in {"goto", "click", "type", "press", "back", "select"}:
                page.wait_for_timeout(600)

        elements = page.evaluate(ELEMENT_SCRIPT)
        text = page.evaluate(
            "() => document.body ? document.body.innerText.slice(0, 20000) : ''"
        )
        screenshot = page.screenshot(full_page=False, type="jpeg", quality=72)

        return {
            "ok": True,
            "url": page.url,
            "title": page.title(),
            "text": text,
            "html": page.content()[:200_000],
            "elements": elements,
            "screenshot_b64": base64.b64encode(screenshot).decode(),
            "steps": steps,
        }


def _perform(page, action: dict[str, Any]) -> None:  # noqa: ANN001
    kind = action.get("type", "")
    selector = action.get("selector")
    value = action.get("text") or action.get("value")
    amount = action.get("amount")

    if kind == "goto":
        page.goto(action.get("url") or "about:blank", wait_until="domcontentloaded", timeout=45_000)
        page.wait_for_timeout(1_200)

    elif kind == "click":
        target = page.locator(selector or "body").first
        target.scroll_into_view_if_needed(timeout=5_000)
        target.click(timeout=10_000)
        try:
            page.wait_for_load_state("domcontentloaded", timeout=20_000)
        except Exception:  # noqa: BLE001
            pass

    elif kind == "type":
        field = page.locator(selector or "input").first
        field.click(timeout=8_000)
        field.fill(value or "")

    elif kind == "press":
        page.keyboard.press(value or "Enter")

    elif kind == "select":
        page.locator(selector or "select").first.select_option(value or "")

    elif kind == "hover":
        page.locator(selector or "body").first.hover()

    elif kind == "scroll":
        page.mouse.wheel(0, int(amount or 800))
        page.wait_for_timeout(600)

    elif kind == "wait":
        page.wait_for_timeout(int(amount or 1_500))

    elif kind == "back":
        page.go_back(wait_until="domcontentloaded")

    elif kind in {"screenshot", "extract", "extract_text", "extract_table"}:
        return  # handled by the caller's final capture

    else:
        raise ValueError(f"unknown action: {kind}")


def close_all() -> None:
    with _lock:
        for entry in _contexts.values():
            try:
                entry["browser"].close()
            except Exception:  # noqa: BLE001
                pass
        _contexts.clear()
