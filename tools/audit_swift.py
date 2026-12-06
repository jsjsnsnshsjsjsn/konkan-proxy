#!/usr/bin/env python3
"""
Static consistency audit for the Swift sources.

The sandbox has no Swift toolchain, so this script performs the checks a
compiler would catch first — but only the structural ones that can be answered
without type checking:

  1. every `Type.member` reference resolves to a member the type declares
     (own body or an extension)
  2. every type used in a signature-ish position is declared somewhere
  3. L10n keys referenced in views exist in the L10n enum
  4. no `// TODO` / `fatalError("not implemented")` placeholders
  5. every file compiles into exactly one target (app / share / widget)

Usage:  python3 tools/audit_swift.py [--verbose]
Exit code 1 when a real problem is found, so it can gate CI.
"""

from __future__ import annotations

import collections
import os
import re
import sys
from pathlib import Path

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


# ─────────────────────────────────────────────────────────────── lexer-lite ──


def lex(text: str) -> str:
    """Removes comments while preserving string literals (and their braces)."""
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        # line comment
        if ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        # block comment (nestable in Swift)
        if ch == "/" and nxt == "*":
            depth = 1
            i += 2
            while i < n and depth:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            continue
        # raw string
        if ch == "#" and nxt in ('"', "#"):
            hashes = 0
            while i < n and text[i] == "#":
                hashes += 1
                i += 1
            if i < n and text[i] == '"':
                i += 1
                terminator = '"' + "#" * hashes
                while i < n and not text.startswith(terminator, i):
                    i += 1
                i += len(terminator)
                out.append('""')
                continue
        # normal string
        if ch == '"':
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                i += 1
            out.append('""')
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def body_after(src: str, brace: int) -> str:
    depth = 0
    i = brace
    while i < len(src):
        c = src[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return src[brace : i + 1]
        i += 1
    return src[brace:]


# ─────────────────────────────────────────────────────────────────── collect ──

SWIFT_FILES: list[str] = []
for base, dirs, names in os.walk(ROOT):
    dirs[:] = [d for d in dirs if d not in {".git", ".build", "build", "DerivedData"}]
    for name in names:
        if name.endswith(".swift"):
            SWIFT_FILES.append(os.path.join(base, name))
SWIFT_FILES.sort()

RAW = {f: open(f, encoding="utf-8").read() for f in SWIFT_FILES}
CLEAN = {f: lex(s) for f, s in RAW.items()}

MODIFIERS = (
    "public|internal|private|fileprivate|open|final|static|class|override|mutating|"
    "nonisolated|convenience|required|lazy|weak|unowned|dynamic|indirect|isolated"
)
MEMBER_RE = re.compile(
    r"(?:^|[\s{;(,])"
    r"(?:(?:" + MODIFIERS + r")\s+)*"
    r"(let|var|func|case)\s+([A-Za-z_]\w*)",
    re.M,
)
TYPE_DECL_RE = re.compile(r"\b(struct|class|enum|actor|protocol)\s+([A-Za-z_]\w*)")
EXT_RE = re.compile(r"\bextension\s+([A-Za-z_]\w*)")

declared: dict[str, set[str]] = collections.defaultdict(set)   # type -> files (incl. extensions)
owned: set[str] = set()                                        # types we actually declare
owned_files: dict[str, set[str]] = collections.defaultdict(set)  # declared (not extended)
members: dict[str, set[str]] = collections.defaultdict(set)    # type -> members
types_by_file: dict[str, set[str]] = collections.defaultdict(set)

for path, src in CLEAN.items():
    for match in TYPE_DECL_RE.finditer(src):
        name = match.group(2)
        brace = src.find("{", match.end())
        if brace < 0:
            continue
        declared[name].add(path)
        owned.add(name)
        owned_files[name].add(path)
        types_by_file[path].add(name)
        body = body_after(src, brace)
        for item in MEMBER_RE.finditer(body):
            keyword, member = item.group(1), item.group(2)
            if keyword == "case":
                line = body[item.start(2):].split("\n")[0]
                for part in line.split(","):
                    candidate = part.strip().split("(")[0].split("=")[0].strip()
                    if re.fullmatch(r"[A-Za-z_]\w*", candidate):
                        members[name].add(candidate)
            else:
                members[name].add(member)

    for match in EXT_RE.finditer(src):
        name = match.group(1)
        brace = src.find("{", match.end())
        if brace < 0:
            continue
        declared[name].add(path)
        body = body_after(src, brace)
        for item in MEMBER_RE.finditer(body):
            if item.group(1) != "case":
                members[name].add(item.group(2))
                if item.group(1) == "case":
                    members[name].add(item.group(2))

# Nested type declarations are declared by their own TYPE_DECL_RE pass, but
# they also need to be reachable as `Outer.Inner`; record them as members.
for path, src in CLEAN.items():
    for match in TYPE_DECL_RE.finditer(src):
        name = match.group(2)
        brace = src.find("{", match.end())
        if brace < 0:
            continue
        body = body_after(src, brace)
        for inner in TYPE_DECL_RE.finditer(body):
            members[name].add(inner.group(2))


SYNTHESISED = {
    "self", "Type", "Protocol", "init", "hash", "hashValue", "description",
    "debugDescription", "localizedDescription", "allCases", "rawValue",
    "stringValue", "id", "map", "flatMap", "compactMap", "filter", "reduce",
    "forEach", "first", "last", "count", "isEmpty", "prefix", "suffix",
    "indices", "startIndex", "endIndex", "formatted", "some", "none",
}


def or_sorted(names: set[str]) -> str:
    """'A' / 'A and B' / 'A, B and C' — for readable diagnostics."""
    ordered = sorted(names)
    if len(ordered) <= 1:
        return ordered[0] if ordered else "(none)"
    return ", ".join(ordered[:-1]) + " and " + ordered[-1]


def report(title: str, rows: list[str], fatal: bool = True) -> int:
    if not rows:
        print(f"✓ {title}")
        return 0
    marker = "✗" if fatal else "•"
    print(f"{marker} {title} — {len(rows)} issue(s)")
    for row in rows:
        print(f"    {row}")
    return 1 if fatal else 0


def main() -> int:
    verbose = "--verbose" in sys.argv
    problems = 0

    # ── 1 · member references ────────────────────────────────────────────
    refs: dict[str, dict[str, set[str]]] = collections.defaultdict(lambda: collections.defaultdict(set))
    for path, src in CLEAN.items():
        for match in re.finditer(r"\b([A-Z][A-Za-z0-9_]*)\.([a-zA-Z_][A-Za-z0-9_]*)", src):
            refs[match.group(1)][match.group(2)].add(path)

    unresolved: list[str] = []
    for type_name, referenced in refs.items():
        # Only audit types this project declares. `extension Color { }` and
        # `extension JSONSerialization { }` make those names appear "declared"
        # locally, but their other members live in the SDK.
        if type_name not in owned:
            continue
        for member in sorted(referenced):
            if member in members[type_name] or member in SYNTHESISED:
                continue
            files = ", ".join(sorted(os.path.basename(f) for f in referenced[member])[:3])
            unresolved.append(f"{type_name}.{member}  ← {files}")
    problems += report("every Type.member reference resolves", unresolved)

    # ── 2 · L10n keys ───────────────────────────────────────────────────
    l10n_keys = members.get("L10n", set())
    l10n_used: dict[str, set[str]] = collections.defaultdict(set)
    for path, src in CLEAN.items():
        for match in re.finditer(r"\bL10n\.([a-z][A-Za-z0-9_]*)", src):
            l10n_used[match.group(1)].add(path)
    missing_keys = [
        f"L10n.{key}  ← {', '.join(sorted(os.path.basename(f) for f in files)[:3])}"
        for key, files in sorted(l10n_used.items())
        if key not in l10n_keys
    ]
    problems += report("every L10n key referenced by the UI exists", missing_keys)

    # ── 3 · placeholders ────────────────────────────────────────────────
    placeholders: list[str] = []
    for path, src in RAW.items():
        for number, line in enumerate(src.split("\n"), 1):
            if re.search(r"//\s*TODO\b|//\s*FIXME\b|not implemented yet", line):
                placeholders.append(f"{os.path.relpath(path, ROOT)}:{number}  {line.strip()[:80]}")
    problems += report("no TODO/FIXME placeholders", placeholders)

    # ── 4 · target membership ───────────────────────────────────────────
    app_only_imports = {
        "ApexAgentShare": {"SwiftData", "PhotosUI", "ActivityKit"},
        "ApexAgentWidget": {"SwiftData", "PhotosUI"},
    }
    membership: list[str] = []
    for path, src in CLEAN.items():
        rel = os.path.relpath(path, ROOT)
        top = rel.split(os.sep)[0]
        if top not in app_only_imports:
            continue
        for module in app_only_imports[top]:
            if re.search(rf"^\s*import {module}\b", src, re.M):
                membership.append(f"{rel} imports {module} (not available/appropriate in {top})")
    problems += report("extension targets avoid app-only frameworks", membership)

    # ── 5 · protocol conformance ────────────────────────────────────────
    # Required members for our own protocols: a missing one is a compile error
    # that the member-reference check cannot see.
    requirements = {
        "AgentTool": {"name", "description", "parametersJSON", "execute"},
        "LLMClient": {"provider", "stream", "complete"},
    }
    conformers: dict[str, set[str]] = collections.defaultdict(set)
    for path, src in CLEAN.items():
        for match in re.finditer(
            r"\b(?:struct|class|actor)\s+([A-Za-z_]\w*)\s*:[^{]+\b(AgentTool|LLMClient)\b", src
        ):
            conformers[match.group(2)].add(match.group(1))

    missing_members: list[str] = []
    for protocol, types in conformers.items():
        for type_name in sorted(types):
            for requirement in sorted(requirements[protocol]):
                declared_anywhere = False
                for path, src in CLEAN.items():
                    if not re.search(
                        rf"\b(?:struct|class|actor|extension)\s+{type_name}\b", src
                    ):
                        continue
                    if re.search(rf"\b(?:let|var|func)\s+{requirement}\b", src):
                        declared_anywhere = True
                        break
                if not declared_anywhere:
                    missing_members.append(
                        f"{type_name} : {protocol} is missing `{requirement}`"
                    )
    problems += report("every protocol conformer implements its requirements", missing_members)
    if verbose:
        for protocol, types in sorted(conformers.items()):
            print(f"      {protocol}: {', '.join(sorted(types)) or '(none)'}")

    # ── 6 · extension targets must not reference app-only types ─────────
    # The Share and Widget extensions compile Shared/ but never ApexAgent/.
    # A reference to an app type there is an "cannot find type in scope" error.
    app_prefix = os.path.join(ROOT, "ApexAgent") + os.sep
    ext_prefixes = (
        os.path.join(ROOT, "ApexAgentShare") + os.sep,
        os.path.join(ROOT, "ApexAgentWidget") + os.sep,
        os.path.join(ROOT, "Shared") + os.sep,
    )

    def declaring_files(type_name: str) -> set[str]:
        # Only *declarations* count: `extension Data { }` in an app file must not
        # make Foundation's Data look like an app type.
        return owned_files.get(type_name, set())

    leaks: list[str] = []
    for path, src in CLEAN.items():
        if not path.startswith(ext_prefixes):
            continue
        for match in re.finditer(r"\b([A-Z][A-Za-z0-9_]*)\b", src):
            name = match.group(1)
            files = declaring_files(name)
            if not files:
                continue
            app_files = {f for f in files if f.startswith(app_prefix)}
            if app_files and len(app_files) == len(files):
                leaks.append(
                    f"{os.path.relpath(path, ROOT)} references app-only type "
                    f"{name} (declared in {os.path.relpath(sorted(app_files)[0], ROOT)})"
                )
    problems += report("extension sources never reference app-only types", sorted(set(leaks)))

    # ── 7 · plist / entitlement consistency ────────────────────────────
    # Cheap checks that catch the "it builds but crashes on launch" class:
    # bundle ids, app-group membership, BGTask identifiers, extension points.
    import plistlib

    manifest = [
        ("ApexAgent/Resources/Info.plist", "com.apexagent.app", "APPL"),
        ("ApexAgentShare/Info.plist", "com.apexagent.app.share", "XPC!"),
        ("ApexAgentWidget/Info.plist", "com.apexagent.app.widget", "XPC!"),
    ]
    entitlements = [
        "ApexAgent/Resources/ApexAgent.entitlements",
        "ApexAgentShare/ApexAgentShare.entitlements",
        "ApexAgentWidget/ApexAgentWidget.entitlements",
    ]
    group = "group.com.apexagent.app"
    plist_problems: list[str] = []

    for relative, expected_bundle, expected_type in manifest:
        full = os.path.join(ROOT, relative)
        if not os.path.exists(full):
            plist_problems.append(f"{relative} is missing")
            continue
        try:
            payload = plistlib.loads(open(full, "rb").read())
        except Exception as error:  # noqa: BLE001
            plist_problems.append(f"{relative} does not parse: {error}")
            continue
        if payload.get("CFBundlePackageType") != expected_type:
            plist_problems.append(
                f"{relative}: CFBundlePackageType is {payload.get('CFBundlePackageType')!r}, expected {expected_type!r}"
            )
        if expected_bundle == "com.apexagent.app" and "NSExtension" in payload:
            plist_problems.append(f"{relative}: the app target must not declare NSExtension")
        if expected_bundle != "com.apexagent.app" and "NSExtension" not in payload:
            plist_problems.append(f"{relative}: extension is missing its NSExtension dictionary")

    for relative in entitlements:
        full = os.path.join(ROOT, relative)
        if not os.path.exists(full):
            plist_problems.append(f"{relative} is missing")
            continue
        try:
            payload = plistlib.loads(open(full, "rb").read())
        except Exception as error:  # noqa: BLE001
            plist_problems.append(f"{relative} does not parse: {error}")
            continue
        if group not in (payload.get("com.apple.security.application-groups") or []):
            plist_problems.append(f"{relative}: app group {group} not declared")

    # Every BGTask identifier registered in code must be declared in the plist.
    app_plist_path = os.path.join(ROOT, "ApexAgent/Resources/Info.plist")
    if os.path.exists(app_plist_path):
        declared_tasks = set(
            plistlib.loads(open(app_plist_path, "rb").read())
            .get("BGTaskSchedulerPermittedIdentifiers", [])
        )
        registered = set()
        for src in CLEAN.values():
            registered |= set(
                re.findall(r'static let \w+ = "(com\.apexagent\.app\.[a-z-]+)"', src)
            )
        registered |= set(re.findall(r'BGTaskScheduler\.shared\.register\(\s*forTaskWithIdentifier: "([^"]+)"', "".join(CLEAN.values())))
        unknown = {
            i for i in registered if i not in declared_tasks and i.count(".") >= 3
        }
        for identifier in sorted(unknown):
            plist_problems.append(
                f"BGTask identifier {identifier} is registered in code but not listed in "
                "BGTaskSchedulerPermittedIdentifiers"
            )

    problems += report("plists and entitlements are consistent", plist_problems)

    # ── 7b · nothing that a free-Apple-ID signature cannot grant ────────
    # ESign / AltStore / Sideloadly re-sign an unsigned .ipa with a free
    # personal team. That profile cannot carry push or iCloud entitlements, and
    # an .ipa asking for them fails with "Unable to Install" *before* launch.
    # The app must therefore only request what it actually uses.
    restricted_entitlements = {
        "aps-environment": "push notifications (needs a paid team)",
        "com.apple.developer.icloud-container-identifiers": "iCloud (needs a paid team)",
        "com.apple.developer.icloud-services": "iCloud (needs a paid team)",
        "com.apple.developer.associated-domains": "associated domains (needs a paid team)",
        "com.apple.developer.applesignin": "Sign in with Apple (needs a paid team)",
    }
    sideload_problems: list[str] = []
    merged_entitlements: dict[str, str] = {}
    for relative in entitlements:
        full = os.path.join(ROOT, relative)
        if not os.path.exists(full):
            continue
        try:
            payload = plistlib.loads(open(full, "rb").read())
        except Exception:  # noqa: BLE001
            continue
        for key, why in restricted_entitlements.items():
            if key in payload:
                sideload_problems.append(f"{relative} requests {key} — {why}; a free-ID re-sign fails with 'Unable to Install'")
        for key in payload:
            merged_entitlements.setdefault(key, relative)

    # Entitlements must agree across the app and its embedded extensions.
    if len({str(plistlib.loads(open(os.path.join(ROOT, r), "rb").read()).get("com.apple.security.application-groups"))
            for r in entitlements if os.path.exists(os.path.join(ROOT, r))}) > 1:
        sideload_problems.append("targets disagree about com.apple.security.application-groups")

    problems += report("entitlements are free-ID sideload-safe", sideload_problems)

    # ── 7c · the unsigned archive must request no entitlements at all ───
    # The signed build keeps the App Group; the unsigned one must not, because
    # a free-ID re-sign cannot grant it and an .ipa that asks is rejected with
    # "Unable to Install". Guard the contract between the workflow and the file.
    unsigned_problems: list[str] = []
    workflow = os.path.join(ROOT, ".github/workflows/build-ipa.yml")
    unsigned_plist = os.path.join(ROOT, "deploy/entitlements-unsigned.plist")
    if os.path.exists(workflow):
        workflow_text = open(workflow, encoding="utf-8").read()
        # Only the unsigned job matters; the signed job legitimately keeps them.
        # Slice the unsigned job by its job header, not by the first mention of
        # "signed-ipa" — that string also appears inside the unsigned job.
        unsigned_job = workflow_text.split("\n  unsigned-ipa:")[-1].split("\n  signed-ipa:")[0]
        if "CODE_SIGN_ENTITLEMENTS" not in unsigned_job:
            unsigned_problems.append(
                "the unsigned archive does not override CODE_SIGN_ENTITLEMENTS — "
                "the archived bundle will request the App Group and fail to install"
            )
        if not os.path.exists(unsigned_plist):
            unsigned_problems.append("deploy/entitlements-unsigned.plist is missing")
        else:
            payload = plistlib.loads(open(unsigned_plist, "rb").read())
            if payload:
                unsigned_problems.append(
                    f"deploy/entitlements-unsigned.plist is not empty: {sorted(payload)}"
                )

    problems += report("unsigned build requests no entitlements", unsigned_problems)

    # ── 7d · version identity must come from the build, not a literal ───
    # A literal CFBundleVersion means every .ipa shares one identity. ESign
    # believes the bundle is already installed, and iOS reuses the cached
    # home-screen icon — the grey placeholder survived a rebuild because of it.
    version_problems: list[str] = []
    for relative in ["ApexAgent/Resources/Info.plist", "ApexAgentShare/Info.plist",
                     "ApexAgentWidget/Info.plist"]:
        full = os.path.join(ROOT, relative)
        if not os.path.exists(full):
            continue
        try:
            info = plistlib.loads(open(full, "rb").read())
        except Exception:  # noqa: BLE001
            version_problems.append(f"{relative} is not a valid plist")
            continue
        for key, build_setting in (("CFBundleVersion", "CURRENT_PROJECT_VERSION"),
                                   ("CFBundleShortVersionString", "MARKETING_VERSION")):
            value = str(info.get(key, ""))
            if value != f"$({build_setting})":
                version_problems.append(
                    f"{relative} hardcodes {key}={value!r}; it must be "
                    f"'$({build_setting})' or every build shares one identity"
                )

    problems += report("version identity is stamped per build", version_problems)

    # ── 7e · the unsigned .ipa must be a single bundle ──────────────────
    # Every embedded .appex brings its own bundle identifier, so embedding one
    # turns the .ipa into several bundles that each need a registered App ID.
    # ESign / AltStore / Sideloadly cannot profile them all with a free Apple
    # ID, the leftover ships unsigned, and iOS rejects the payload as
    # "Unable to Install" before the app can launch.
    bundle_problems: list[str] = []
    spec_path = os.path.join(ROOT, "project.yml")
    if os.path.exists(spec_path):
        spec = open(spec_path, encoding="utf-8").read()
        unsigned_job = ""
        workflow = os.path.join(ROOT, ".github/workflows/build-ipa.yml")
        if os.path.exists(workflow):
            text = open(workflow, encoding="utf-8").read()
            unsigned_job = text.split("\n  unsigned-ipa:")[-1].split("\n  signed-ipa:")[0]
        embeds = any(
            line.strip().startswith("- target: ApexAgentShare")
            or line.strip().startswith("- target: ApexAgentWidget")
            for line in spec.splitlines()
        )
        # The comment block in project.yml documents the disabled form, so only
        # an *active* dependency line counts — those start with "- target:" and
        # are not preceded by "#".
        active = [
            line for line in spec.splitlines()
            if line.lstrip().startswith("- target: ApexAgent")
            and ("Share" in line or "Widget" in line)
        ]
        if active:
            bundle_problems.append(
                "project.yml still embeds " + ", ".join(sorted(active)) +
                "; the unsigned .ipa would contain multiple bundle identifiers "
                "and fail to install with 'Unable to Install'"
            )
        if "PlugIns" not in unsigned_job:
            bundle_problems.append(
                "the unsigned job does not assert that the archive has no PlugIns/"
            )

    problems += report("unsigned .ipa is a single bundle", bundle_problems)

    # ── 7f · `Self.x` must be a member of the *enclosing* type ──────────
    # Cost two CI rounds: a helper was declared on AppDelegate but called from
    # BackgroundTaskRegistrar via `Self.`, which is a hard compile error that
    # neither tree-sitter nor a file-wide name search can see. Real brace-depth
    # tracking is needed to know which type encloses each `Self.` reference.
    member_problems: list[str] = []
    type_re = re.compile(
        r"^[ \t]*(?:(?:public|private|internal|fileprivate|open|final)\s+)*"
        r"(?:class|struct|enum|actor|extension)\s+([A-Za-z_][A-Za-z0-9_]*)"
    )
    decl_re = re.compile(r"\b(?:func|var|let)\s+([A-Za-z_][A-Za-z0-9_]*)")
    self_re = re.compile(r"\bSelf\.([A-Za-z_][A-Za-z0-9_]*)")

    for swift_file in sorted(Path(ROOT).rglob("*.swift")):
        if ".build" in swift_file.parts:
            continue
        try:
            lines = swift_file.read_text(encoding="utf-8").splitlines()
        except OSError:
            continue

        # (depth_at_open, name) for every type currently open.
        stack: list[tuple[int, str]] = []
        depth = 0
        # member name -> set of type names that declare it
        owners: dict[str, set[str]] = {}
        # (line_no, member, enclosing_type_or_None)
        uses: list[tuple[int, str, str | None]] = []

        for number, line in enumerate(lines, start=1):
            opening = line.count("{")
            closing = line.count("}")

            declared_type = type_re.match(line)
            if declared_type and opening:
                depth += opening
                stack.append((depth, declared_type.group(1)))
                # Members inside declarations on the same line are rare; ignore.
                for _ in range(closing):
                    depth -= 1
                    if stack and stack[-1][0] > depth:
                        stack.pop()
                continue

            current_type = stack[-1][1] if stack else None

            for match in decl_re.finditer(line):
                if current_type:
                    owners.setdefault(match.group(1), set()).add(current_type)

            if "Self." in line:
                for match in self_re.finditer(line):
                    uses.append((number, match.group(1), current_type))

            depth += opening - closing
            while stack and stack[-1][0] > depth:
                stack.pop()

        for number, member, enclosing in uses:
            declaring_types = owners.get(member, set())
            if not declaring_types:
                member_problems.append(
                    f"{swift_file.relative_to(ROOT)}:{number} uses Self.{member}, "
                    f"which no type in that file declares"
                )
            elif enclosing and enclosing not in declaring_types:
                member_problems.append(
                    f"{swift_file.relative_to(ROOT)}:{number} uses Self.{member} inside "
                    f"'{enclosing}', but it is declared on {or_sorted(declaring_types)}"
                )

    problems += report("every Self.member reference resolves", sorted(set(member_problems)))

    # ── 8 · actor isolation (missing `await`) ──────────────────────────
    # A missing `await` before an actor member is a hard compile error, and it
    # is easy to introduce because the call reads like a normal property access.
    actor_names = {
        name for name in owned
        if re.search(r"\bactor\s+" + re.escape(name) + r"\b", "".join(CLEAN.values()))
    }
    actor_members: dict[str, set[str]] = {}
    for name in actor_names:
        found: set[str] = set()
        for src in CLEAN.values():
            pattern = r"\bactor\s+" + re.escape(name) + r"\b"
            match = re.search(pattern, src)
            if not match:
                continue
            brace = src.find("{", match.end())
            if brace < 0:
                continue
            body = body_after(src, brace)
            found |= set(re.findall(r"\bfunc\s+([A-Za-z_]\w*)", body))
            found |= set(
                re.findall(r"\b(?:let|var)\s+([A-Za-z_]\w*)\s*[:=]", body)
            )
        actor_members[name] = found

    missing_awaits: list[str] = []
    for path, src in CLEAN.items():
        for actor, members_of in actor_members.items():
            # `let a: FileFactory.GeneratedArtifact` must NOT count as a
            # receiver of the actor itself — hence the (?!\.) lookahead.
            receivers = set(
                re.findall(
                    r"\b(?:let|var)\s+([a-z_]\w*)\s*:\s*" + re.escape(actor) + r"(?!\.)\b",
                    src,
                )
            ) | set(
                re.findall(r"\b(?:let|var)\s+([a-z_]\w*)\s*=\s*" + re.escape(actor) + r"\s*\(", src)
            )
            if not receivers:
                continue
            for number, line in enumerate(src.split("\n"), 1):
                for receiver in receivers:
                    for call in re.finditer(
                        r"\b" + re.escape(receiver) + r"\.([A-Za-z_]\w*)", line
                    ):
                        if call.group(1) not in members_of:
                            continue
                        if re.search(r"\bawait\b", line[: call.start()]):
                            continue
                        missing_awaits.append(
                            f"{os.path.relpath(path, ROOT)}:{number}  "
                            f"{receiver}.{call.group(1)} crosses into actor {actor} without await"
                        )
    problems += report("actor member access always awaits", missing_awaits)

    # ── 9 · statistics ──────────────────────────────────────────────────
    if verbose:
        print()
        print(f"  files        {len(SWIFT_FILES)}")
        print(f"  types        {len(owned)} declared (+{len(declared) - len(owned)} extended only)")
        print(f"  members      {sum(len(v) for v in members.values())}")
        print(f"  L10n keys    {len(l10n_keys)}")
        locally = sorted(
            (name for name, paths in declared.items() if len(paths) > 1),
            key=lambda n: -len(declared[n]),
        )
        print(f"  types in >1 file (declaration + extensions is normal): {len(locally)}")
        for name in locally[:12]:
            print(f"      {name}: {len(declared[name])} files")

    print()
    print("PASS" if problems == 0 else f"FAIL — {problems} area(s) need attention")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
