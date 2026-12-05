"""
Search + readable extraction.

Provider chain: Tavily → Serper → DuckDuckGo (HTML). Every provider returns the
same shape so the iOS tool can format results uniformly:

    {"query", "answer", "results": [{title, url, content, score}], "engine"}
"""

from __future__ import annotations

import html as html_lib
import os
import re
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

import httpx

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0 Safari/537.36 ApexAgent/1.0"
)
TIMEOUT = httpx.Timeout(45.0, connect=12.0)


# ────────────────────────────────────────────────────────────────────── public ──


def search(query: str, depth: str = "standard", max_results: int = 8) -> dict[str, Any]:
    attempts: list[str] = []

    tavily_key = os.getenv("TAVILY_API_KEY", "").strip()
    if tavily_key:
        try:
            return _tavily(query, tavily_key, depth, max_results)
        except Exception as error:  # noqa: BLE001
            attempts.append(f"tavily: {error}")

    serper_key = os.getenv("SERPER_API_KEY", "").strip()
    if serper_key:
        try:
            return _serper(query, serper_key, max_results)
        except Exception as error:  # noqa: BLE001
            attempts.append(f"serper: {error}")

    try:
        return _duckduckgo(query, max_results, depth)
    except Exception as error:  # noqa: BLE001
        attempts.append(f"duckduckgo: {error}")

    return {
        "query": query,
        "answer": None,
        "results": [],
        "engine": "none",
        "error": "; ".join(attempts) or "no search provider configured",
    }


def fetch(url: str, render_js: bool = False) -> dict[str, Any]:
    """Returns clean markdown for a URL, falling back to Playwright."""
    parsed = urlparse(url)
    if parsed.scheme not in {"http", "https"}:
        return {"url": url, "title": "", "markdown": "", "status": 400, "error": "invalid scheme"}

    if render_js:
        rendered = _render_with_playwright(url)
        if rendered:
            return rendered

    try:
        with httpx.Client(timeout=TIMEOUT, follow_redirects=True, headers={"User-Agent": USER_AGENT}) as client:
            response = client.get(url)
        content_type = response.headers.get("content-type", "")
        if "html" not in content_type and "text" not in content_type:
            return {
                "url": url,
                "title": "",
                "markdown": f"[binary content: {content_type}, {len(response.content)} bytes]",
                "status": response.status_code,
            }
        return {
            "url": str(response.url),
            "title": _title(response.text),
            "markdown": readabilize(response.text),
            "status": response.status_code,
        }
    except Exception as error:  # noqa: BLE001
        rendered = _render_with_playwright(url)
        if rendered:
            return rendered
        return {"url": url, "title": "", "markdown": "", "status": 0, "error": str(error)}


# ─────────────────────────────────────────────────────────────────── providers ──


def _tavily(query: str, api_key: str, depth: str, max_results: int) -> dict[str, Any]:
    payload = {
        "api_key": api_key,
        "query": query,
        "max_results": max_results,
        "search_depth": "basic" if depth == "quick" else "advanced",
        "include_answer": "advanced" if depth == "advanced" else True,
        "include_raw_content": True,
    }
    with httpx.Client(timeout=TIMEOUT) as client:
        response = client.post("https://api.tavily.com/search", json=payload)
        response.raise_for_status()
        data = response.json()

    results = [
        {
            "title": item.get("title", ""),
            "url": item.get("url", ""),
            "content": (item.get("raw_content") or item.get("content") or "")[:12_000],
            "score": item.get("score"),
        }
        for item in data.get("results", [])
    ]
    return {"query": query, "answer": data.get("answer"), "results": results, "engine": "tavily"}


def _serper(query: str, api_key: str, max_results: int) -> dict[str, Any]:
    with httpx.Client(timeout=TIMEOUT) as client:
        response = client.post(
            "https://google.serper.dev/search",
            headers={"X-API-KEY": api_key, "Content-Type": "application/json"},
            json={"q": query, "num": max_results},
        )
        response.raise_for_status()
        data = response.json()

    results = []
    for item in data.get("organic", [])[:max_results]:
        content = item.get("snippet", "")
        try:
            extracted = fetch(item.get("link", ""))
            if extracted.get("markdown"):
                content = extracted["markdown"][:8_000]
        except Exception:  # noqa: BLE001
            pass
        results.append(
            {
                "title": item.get("title", ""),
                "url": item.get("link", ""),
                "content": content,
                "score": None,
            }
        )
    answer = None
    if data.get("answerBox"):
        box = data["answerBox"]
        answer = box.get("answer") or box.get("snippet")
    return {"query": query, "answer": answer, "results": results, "engine": "serper"}


def _duckduckgo(query: str, max_results: int, depth: str) -> dict[str, Any]:
    with httpx.Client(timeout=TIMEOUT, follow_redirects=True, headers={"User-Agent": USER_AGENT}) as client:
        response = client.post("https://html.duckduckgo.com/html/", data={"q": query})
        response.raise_for_status()
        page = response.text

    results: list[dict[str, Any]] = []
    for match in re.finditer(
        r'<a[^>]+class="result__a"[^>]+href="([^"]+)"[^>]*>(.*?)</a>', page, re.S
    ):
        link, title = match.group(1), _strip(match.group(2))
        if "uddg=" in link:
            query_string = parse_qs(urlparse(link).query)
            link = unquote(query_string.get("uddg", [link])[0])
        if not link.startswith("http"):
            continue
        results.append({"title": title, "url": link, "content": "", "score": None})
        if len(results) >= max_results:
            break

    for index, match in enumerate(
        re.finditer(r'<a[^>]+class="result__snippet"[^>]*>(.*?)</a>', page, re.S)
    ):
        if index < len(results):
            results[index]["content"] = _strip(match.group(1))

    if depth != "quick":
        for item in results[:3]:
            if item["content"]:
                continue
            extracted = fetch(item["url"])
            if extracted.get("markdown"):
                item["content"] = extracted["markdown"][:6_000]

    return {"query": query, "answer": None, "results": results, "engine": "duckduckgo"}


def _render_with_playwright(url: str) -> dict[str, Any] | None:
    try:
        from playwright.sync_api import sync_playwright
    except Exception:  # noqa: BLE001
        return None

    try:
        with sync_playwright() as playwright:
            browser = playwright.chromium.launch(args=["--no-sandbox", "--disable-dev-shm-usage"])
            page = browser.new_page(user_agent=USER_AGENT)
            page.goto(url, wait_until="domcontentloaded", timeout=45_000)
            page.wait_for_timeout(1_500)
            html = page.content()
            title = page.title()
            browser.close()
        return {"url": url, "title": title, "markdown": readabilize(html), "status": 200}
    except Exception:  # noqa: BLE001
        return None


# ────────────────────────────────────────────────────────────────── extraction ──


def readabilize(html: str) -> str:
    """Readable markdown. Prefers trafilatura, then a regex cleanup pass."""
    try:
        import trafilatura

        extracted = trafilatura.extract(
            html, include_links=True, include_tables=True, output_format="markdown"
        )
        if extracted and len(extracted) > 200:
            return extracted[:60_000]
    except Exception:  # noqa: BLE001
        pass

    text = re.sub(r"<script[\s\S]*?</script>", " ", html, flags=re.I)
    text = re.sub(r"<style[\s\S]*?</style>", " ", text, flags=re.I)
    text = re.sub(r"<noscript[\s\S]*?</noscript>", " ", text, flags=re.I)
    text = re.sub(r"<svg[\s\S]*?</svg>", " ", text, flags=re.I)
    text = re.sub(r"<!--[\s\S]*?-->", " ", text)

    article = re.search(r"<article[\s\S]*?</article>", text, flags=re.I)
    main = re.search(r"<main[\s\S]*?</main>", text, flags=re.I)
    if article:
        text = article.group(0)
    elif main:
        text = main.group(0)

    text = re.sub(r"<h([1-6])[^>]*>([\s\S]*?)</h\1>", lambda m: "\n" + "#" * int(m.group(1)) + " " + _strip(m.group(2)) + "\n", text, flags=re.I)
    text = re.sub(r"<(br|/p|/div|/li|/tr)[^>]*>", "\n", text, flags=re.I)
    text = re.sub(r"<[^>]+>", " ", text)
    text = html_lib.unescape(text)
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()[:60_000]


def _strip(fragment: str) -> str:
    return html_lib.unescape(re.sub(r"<[^>]+>", " ", fragment)).strip()


def _title(html: str) -> str:
    match = re.search(r"<title[^>]*>([\s\S]*?)</title>", html, flags=re.I)
    return _strip(match.group(1)) if match else ""
