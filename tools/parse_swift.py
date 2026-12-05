#!/usr/bin/env python3
"""
Parses every Swift source with tree-sitter-swift and reports syntax errors.

This is the closest thing to `swiftc -parse` available without a Swift
toolchain: it catches unbalanced braces, malformed declarations, broken
string interpolation and truncated expressions before Xcode ever sees them.

    pip install tree_sitter tree_sitter_swift
    python3 tools/parse_swift.py [--max-errors N]
"""

from __future__ import annotations

import os
import re
import sys

from tree_sitter import Language, Parser
import tree_sitter_swift

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LANGUAGE = Language(tree_sitter_swift.language())


def collect(path: str) -> list[str]:
    files: list[str] = []
    for base, dirs, names in os.walk(path):
        dirs[:] = [d for d in dirs if d not in {".git", ".build", "build", "DerivedData"}]
        files.extend(
            os.path.join(base, n) for n in names if n.endswith(".swift")
        )
    return sorted(files)


def error_nodes(node, out: list, depth: int = 0) -> None:
    if node.type == "ERROR" or node.is_missing:
        out.append(node)
        return
    for child in node.children:
        error_nodes(child, out, depth + 1)


# tree-sitter-swift 0.7.x does not yet accept `await` in a condition position
# (`if await a.b, await c.d {`), which is valid Swift 5.5+. Before reporting an
# error we retry with the `await` keyword removed: if the file then parses, the
# error was the grammar's, not the code's.
AWAIT_KEYWORD = re.compile(rb"\bawait\s+")


def genuinely_broken(parser: Parser, source: bytes) -> bool:
    if not parser.parse(source).root_node.has_error:
        return False
    return parser.parse(AWAIT_KEYWORD.sub(b"", source)).root_node.has_error


def main() -> int:
    limit = 3
    if "--max-errors" in sys.argv:
        limit = int(sys.argv[sys.argv.index("--max-errors") + 1])

    parser = Parser(LANGUAGE)
    files = collect(ROOT)
    broken = 0
    total_errors = 0

    for path in files:
        source = open(path, "rb").read()
        tree = parser.parse(source)
        if not tree.root_node.has_error:
            continue
        if not genuinely_broken(parser, source):
            continue

        broken += 1
        errors: list = []
        error_nodes(tree.root_node, errors)
        total_errors += len(errors)
        rel = os.path.relpath(path, ROOT)
        print(f"\n✗ {rel}  ({len(errors)} error node(s))")

        for node in errors[:limit]:
            start = node.start_point
            end = node.end_point
            snippet = source[node.start_byte:node.end_byte][:200].decode("utf-8", "replace")
            snippet = snippet.replace("\n", "\n      ")
            print(f"    line {start[0] + 1}:{start[1] + 1} → {end[0] + 1}:{end[1] + 1}  type={node.type}")
            print(f"      {snippet}")

    print()
    if broken:
        print(f"FAIL — {broken}/{len(files)} files have syntax errors ({total_errors} nodes)")
        return 1
    print(f"PASS — all {len(files)} Swift files parse cleanly")
    return 0


if __name__ == "__main__":
    sys.exit(main())
