"""
Memory
======

A small durable store so the agent stops asking the same questions twice.

Deliberately boring: SQLite, keyword recall, no embeddings. An embedding index
would need a second API key and a network round-trip on every launch, and the
thing that actually makes memory feel useful — remembering "I always want
Kurdish answers" and "the repo is jsjsnsnshsjsjsn/konkan-proxy" — is solved by
matching words, not vectors.

Facts are extracted from what the user says, weighted by recency and reuse, and
injected as a short context block before each turn.
"""

from __future__ import annotations

import os
import re
import sqlite3
import time
from pathlib import Path
from typing import Any

DB_PATH = Path(os.getenv("APEX_MEMORY_DB", Path.home() / ".apexagent" / "memory.sqlite3"))

# Trivial words carry no signal and would match everything.
STOPWORDS = {
    "the", "and", "for", "with", "that", "this", "from", "have", "will", "been",
    "was", "were", "are", "you", "your", "but", "not", "can", "all", "any",
    "how", "what", "when", "who", "why", "does", "did", "into", "than", "then",
    "them", "they", "there", "here", "about", "would", "could", "should",
    "بکە", "بۆ", "لە", "وە", "کە", "ئەم", "ئەو", "چی", "چۆن",
}

# A fact worth keeping is explicit: "I prefer", "my repo is", "always use".
FACT_MARKERS = (
    "i prefer", "i want", "i always", "i never", "i use", "my ", "remember",
    "always use", "never use", "call me", "my name is",
    "دەمەوێت", "هەرگیز", "هەمیشە", "ناوم", "پرۆژەکەم",
)


class Memory:
    """Durable facts plus a rolling transcript summary."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = path or DB_PATH
        self._ready = False
        self._connect()

    def _connect(self) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with self._db() as db:
                db.execute("""
                    CREATE TABLE IF NOT EXISTS facts (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        text TEXT NOT NULL UNIQUE,
                        tokens TEXT NOT NULL,
                        created_at REAL NOT NULL,
                        hits INTEGER NOT NULL DEFAULT 1
                    )
                """)
            self._ready = True
        except Exception:  # noqa: BLE001 — a read-only disk must not break the app
            self._ready = False

    def _db(self) -> sqlite3.Connection:
        connection = sqlite3.connect(self.path, timeout=5.0)
        connection.row_factory = sqlite3.Row
        return connection

    # ── writing ─────────────────────────────────────────────────────

    def remember(self, user_text: str, assistant_text: str = "") -> None:
        """Extracts durable facts from one exchange.

        Conservative on purpose: a store full of noise is worse than an empty
        one, because it burns context on every turn.
        """
        if not self._ready:
            return
        try:
            for candidate in self._extract(user_text):
                self._insert(candidate)
            # Remember the subject of a long exchange, not its wording.
            if len(assistant_text) > 400 and user_text.strip():
                self._insert(_condense(user_text))
        except Exception:  # noqa: BLE001
            pass

    def _insert(self, text: str) -> None:
        text = re.sub(r"\s+", " ", text).strip()
        if not (12 <= len(text) <= 300):
            return
        tokens = _tokenise(text)
        if not tokens:
            return
        try:
            with self._db() as db:
                db.execute(
                    "INSERT INTO facts (text, tokens, created_at) VALUES (?, ?, ?) "
                    "ON CONFLICT(text) DO UPDATE SET hits = hits + 1",
                    (text, " ".join(tokens), time.time()),
                )
        except Exception:  # noqa: BLE001
            pass

    def _extract(self, text: str) -> list[str]:
        lowered = text.lower()
        if not any(marker in lowered for marker in FACT_MARKERS):
            return []
        # Split into sentences and keep the declarative ones.
        pieces = re.split(r"(?<=[.!?۔؟])\s+|\n+", text)
        keep = [
            piece.strip()
            for piece in pieces
            if 12 <= len(piece.strip()) <= 300
            and any(marker in piece.lower() for marker in FACT_MARKERS)
        ]
        return keep[:3]

    # ── reading ─────────────────────────────────────────────────────

    def recall(self, query: str, limit: int = 6) -> list[str]:
        """Keyword match, scored by overlap, recency and reuse."""
        if not self._ready:
            return []
        wanted = set(_tokenise(query))
        if not wanted:
            return []
        try:
            with self._db() as db:
                rows = db.execute(
                    "SELECT text, tokens, created_at, hits FROM facts "
                    "ORDER BY created_at DESC LIMIT 500"
                ).fetchall()
        except Exception:  # noqa: BLE001
            return []

        now = time.time()
        scored: list[tuple[float, str]] = []
        for row in rows:
            tokens = set(row["tokens"].split())
            overlap = len(wanted & tokens)
            if not overlap:
                continue
            age_days = max((now - row["created_at"]) / 86_400, 0.0)
            score = overlap + min(row["hits"], 5) * 0.2 - min(age_days, 30) * 0.02
            scored.append((score, row["text"]))

        scored.sort(reverse=True)
        return [text for _, text in scored[:limit]]

    def context_block(self, query: str = "", limit: int = 6) -> str:
        """The text injected before a turn. Empty when nothing is relevant."""
        facts = self.recall(query, limit) if query else self.recent(limit)
        if not facts:
            return ""
        lines = "\n".join(f"- {fact}" for fact in facts)
        return (
            "## Remembered context\n"
            "Facts the user has stated before. Use them when relevant; do not "
            "recite them back unprompted.\n"
            f"{lines}"
        )

    def recent(self, limit: int = 6) -> list[str]:
        if not self._ready:
            return []
        try:
            with self._db() as db:
                rows = db.execute(
                    "SELECT text FROM facts ORDER BY hits DESC, created_at DESC LIMIT ?",
                    (limit,),
                ).fetchall()
            return [row["text"] for row in rows]
        except Exception:  # noqa: BLE001
            return []

    def forget_all(self) -> int:
        if not self._ready:
            return 0
        try:
            with self._db() as db:
                removed = db.execute("DELETE FROM facts").rowcount
            return int(removed or 0)
        except Exception:  # noqa: BLE001
            return 0

    def stats(self) -> dict[str, Any]:
        if not self._ready:
            return {"facts": 0, "available": False}
        try:
            with self._db() as db:
                count = db.execute("SELECT COUNT(*) AS n FROM facts").fetchone()["n"]
            return {"facts": int(count), "available": True}
        except Exception:  # noqa: BLE001
            return {"facts": 0, "available": False}


def _tokenise(text: str) -> list[str]:
    words = re.findall(r"[\w\u0600-\u06FF']+", text.lower())
    return [word for word in words if len(word) > 2 and word not in STOPWORDS]


def _condense(text: str) -> str:
    """First meaningful sentence, trimmed — the gist of a long ask."""
    sentence = re.split(r"(?<=[.!?۔؟])\s+", text.strip())[0]
    return sentence[:200]
