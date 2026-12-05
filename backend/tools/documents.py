"""
Document extraction and rendering.

  extract()     PDF / DOCX / PPTX / XLSX / CSV / HTML / code → markdown-ish text
  render_pdf()  markdown → styled PDF (WeasyPrint), with a ReportLab fallback
"""

from __future__ import annotations

import csv
import io
import os
import subprocess
from pathlib import Path
from typing import Any

MAX_CHARS = 200_000


def extract(path: Path, filename: str = "") -> dict[str, Any]:
    suffix = path.suffix.lower()
    name = filename or path.name

    try:
        if suffix == ".pdf":
            text, pages = _pdf(path)
        elif suffix in {".docx", ".doc"}:
            text, pages = _docx(path)
        elif suffix in {".pptx", ".ppt"}:
            text, pages = _pptx(path)
        elif suffix in {".xlsx", ".xlsm", ".xls"}:
            text, pages = _xlsx(path)
        elif suffix in {".csv", ".tsv"}:
            text, pages = _csv(path), 1
        elif suffix in {".html", ".htm"}:
            from tools.search import readabilize

            text = readabilize(path.read_text(errors="ignore"))
            pages = 1
        elif suffix in {
            ".md", ".txt", ".json", ".yml", ".yaml", ".py", ".swift", ".js", ".ts",
            ".sh", ".xml", ".kt", ".go", ".rs", ".java",
        }:
            text = path.read_text(errors="ignore")
            pages = max(1, len(text) // 3_000)
        elif suffix == ".zip":
            text, pages = _zip_listing(path)
        else:
            # Last resort: let Pandoc try.
            text = _pandoc(path)
            pages = max(1, len(text) // 3_000)

        return {
            "markdown": (text or "")[:MAX_CHARS],
            "pages": pages,
            "bytes": path.stat().st_size,
            "filename": name,
            "extractor": suffix.lstrip("."),
        }
    except Exception as error:  # noqa: BLE001
        return {
            "markdown": "",
            "pages": 0,
            "bytes": path.stat().st_size if path.exists() else 0,
            "filename": name,
            "error": str(error),
        }


# ────────────────────────────────────────────────────────────────── extractors ──


def _pdf(path: Path) -> tuple[str, int]:
    try:
        import pdfplumber

        pages: list[str] = []
        with pdfplumber.open(path) as pdf:
            for index, page in enumerate(pdf.pages[:80]):
                pages.append(f"--- page {index + 1} ---\n{page.extract_text() or ''}")
        if pages:
            return "\n\n".join(pages), len(pages)
    except Exception:  # noqa: BLE001
        pass

    result = subprocess.run(
        ["pdftotext", "-layout", str(path), "-"],
        capture_output=True, text=True, timeout=120, check=False,
    )
    text = result.stdout or ""
    return text, max(1, text.count("\f") + 1)


def _docx(path: Path) -> tuple[str, int]:
    try:
        import docx

        document = docx.Document(str(path))
        lines: list[str] = []

        for paragraph in document.paragraphs:
            if paragraph.text.strip():
                style = (paragraph.style.name or "").lower()
                if style.startswith("heading"):
                    level = "".join(ch for ch in style if ch.isdigit()) or "2"
                    lines.append("#" * min(6, int(level)) + " " + paragraph.text.strip())
                elif style.startswith("title"):
                    lines.append("# " + paragraph.text.strip())
                elif style.startswith("list"):
                    lines.append("- " + paragraph.text.strip())
                else:
                    lines.append(paragraph.text.strip())

        for table in document.tables:
            lines.append("")
            for row_index, row in enumerate(table.rows):
                cells = [cell.text.strip().replace("\n", " ") for cell in row.cells]
                lines.append("| " + " | ".join(cells) + " |")
                if row_index == 0:
                    lines.append("|" + "---|" * len(cells))
            lines.append("")

        return "\n".join(lines), max(1, len(lines) // 40)
    except Exception:  # noqa: BLE001
        return _pandoc(path), 1


def _pptx(path: Path) -> tuple[str, int]:
    try:
        from pptx import Presentation

        presentation = Presentation(str(path))
        lines: list[str] = []
        for index, slide in enumerate(presentation.slides, start=1):
            lines.append(f"## Slide {index}")
            for shape in slide.shapes:
                if shape.has_text_frame and shape.text_frame.text.strip():
                    lines.append(shape.text_frame.text.strip())
            lines.append("")
        return "\n".join(lines), len(presentation.slides)
    except Exception:  # noqa: BLE001
        return _pandoc(path), 1


def _xlsx(path: Path) -> tuple[str, int]:
    try:
        import openpyxl

        workbook = openpyxl.load_workbook(str(path), data_only=False)
        lines: list[str] = []
        for sheet in workbook.worksheets:
            lines.append(f"## Sheet: {sheet.title}")
            for row in sheet.iter_rows(values_only=True, max_row=400):
                if row is None or all(cell is None for cell in row):
                    continue
                cells = ["" if cell is None else str(cell) for cell in row]
                lines.append("| " + " | ".join(cells) + " |")
            lines.append("")
        return "\n".join(lines), len(workbook.worksheets)
    except Exception:  # noqa: BLE001
        return _pandoc(path), 1


def _csv(path: Path) -> str:
    delimiter = "\t" if path.suffix.lower() == ".tsv" else ","
    rows: list[str] = []
    with path.open(newline="", errors="ignore") as handle:
        reader = csv.reader(handle, delimiter=delimiter)
        for index, row in enumerate(reader):
            if index > 2_000:
                break
            rows.append("| " + " | ".join(cell.strip() for cell in row) + " |")
            if index == 0:
                rows.append("|" + "---|" * len(row))
    return "\n".join(rows)


def _zip_listing(path: Path) -> tuple[str, int]:
    import zipfile

    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()[:500]
        lines = [f"# Archive: {path.name} ({len(archive.infolist())} entries)", ""]
        for entry in entries:
            lines.append(f"- {entry.filename} ({entry.file_size} B)")
    return "\n".join(lines), 1


def _pandoc(path: Path) -> str:
    if not shutil_which("pandoc"):
        return ""
    result = subprocess.run(
        ["pandoc", str(path), "-t", "gfm", "--wrap=none"],
        capture_output=True, text=True, timeout=120, check=False,
    )
    return result.stdout or ""


def shutil_which(program: str) -> bool:
    from shutil import which

    return which(program) is not None


# ───────────────────────────────────────────────────────────────── render pdf ──

_THEMES = {
    "luxury": {
        "ink": "#0B0D10", "body": "#1F2328", "accent": "#C9A227",
        "surface": "#FFFFFF", "page": "#FAFAF7", "code": "#F6F7F9",
    },
    "minimal": {
        "ink": "#111111", "body": "#333333", "accent": "#666666",
        "surface": "#FFFFFF", "page": "#FFFFFF", "code": "#F5F5F5",
    },
    "technical": {
        "ink": "#0F172A", "body": "#1E293B", "accent": "#2563EB",
        "surface": "#FFFFFF", "page": "#FFFFFF", "code": "#F1F5F9",
    },
    "report": {
        "ink": "#1F2937", "body": "#374151", "accent": "#B45309",
        "surface": "#FFFFFF", "page": "#FFFDF8", "code": "#FEF6E7",
    },
}


def render_pdf(markdown: str, title: str = "ApexAgent document", theme: str = "luxury") -> bytes:
    palette = _THEMES.get(theme, _THEMES["luxury"])
    body_html = _markdown_to_html(markdown)

    document = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>{_escape(title)}</title>
<style>
  @page {{
    size: A4;
    margin: 20mm 18mm;
    @bottom-center {{
      content: "ApexAgent · page " counter(page) " of " counter(pages);
      font-family: -apple-system, "Helvetica Neue", Arial, sans-serif;
      font-size: 8pt; color: #9CA3AF;
    }}
  }}
  html, body {{ background: {palette['page']}; color: {palette['body']}; }}
  body {{
    font-family: -apple-system, "Helvetica Neue", "Noto Sans Arabic", Arial, sans-serif;
    font-size: 10.5pt; line-height: 1.62; margin: 0;
  }}
  .sheet {{ background: {palette['surface']}; padding: 14mm 12mm; }}
  .cover {{ border-top: 4px solid {palette['accent']}; padding-top: 10mm; margin-bottom: 8mm; }}
  .cover h1 {{ font-size: 26pt; color: {palette['ink']}; margin: 0 0 4mm; letter-spacing: -0.01em; }}
  .cover .meta {{ font-size: 8.5pt; color: #9CA3AF; letter-spacing: 0.06em; text-transform: uppercase; }}
  h1, h2, h3, h4 {{ color: {palette['ink']}; line-height: 1.25; break-after: avoid; }}
  h1 {{ font-size: 18pt; margin: 9mm 0 3mm; }}
  h2 {{ font-size: 13.5pt; margin: 7mm 0 2.5mm; border-bottom: 0.6pt solid #E5E7EB; padding-bottom: 1.5mm; }}
  h3 {{ font-size: 11.5pt; margin: 6mm 0 2mm; }}
  p {{ margin: 0 0 3.5mm; text-align: justify; }}
  a {{ color: #1A5FB4; text-decoration: none; }}
  ul, ol {{ margin: 0 0 3.5mm; padding-inline-start: 6mm; }}
  li {{ margin-bottom: 1.5mm; }}
  li::marker {{ color: {palette['accent']}; }}
  code {{
    font-family: "SF Mono", Menlo, Consolas, monospace; font-size: 8.8pt;
    background: {palette['code']}; padding: 0.1em 0.3em; border-radius: 3px;
    direction: ltr; unicode-bidi: isolate;
  }}
  pre {{
    background: {palette['code']}; border-inline-start: 2.5pt solid {palette['accent']};
    border-radius: 5px; padding: 3.5mm 4mm; overflow-x: auto;
    direction: ltr; text-align: left; break-inside: avoid;
    font-size: 8.4pt; line-height: 1.5;
  }}
  pre code {{ background: none; padding: 0; }}
  blockquote {{
    margin: 0 0 4mm; padding: 2mm 4mm; border-inline-start: 2.5pt solid {palette['accent']};
    color: #6B7280; font-style: italic; break-inside: avoid;
  }}
  table {{ border-collapse: collapse; width: 100%; margin: 0 0 4.5mm; font-size: 9pt; break-inside: avoid; }}
  th, td {{ border: 0.6pt solid #E5E7EB; padding: 1.8mm 2.4mm; text-align: start; vertical-align: top; }}
  th {{ background: {palette['code']}; color: {palette['ink']}; font-weight: 600; }}
  tbody tr:nth-child(even) {{ background: {palette['page']}; }}
  hr {{ border: none; border-top: 0.6pt solid #E5E7EB; margin: 7mm 0; }}
  img {{ max-width: 100%; }}
</style>
</head>
<body>
<div class="sheet">
  <div class="cover">
    <div class="meta">ApexAgent · {_today()}</div>
    <h1>{_escape(title)}</h1>
  </div>
  {body_html}
</div>
</body>
</html>"""

    try:
        from weasyprint import HTML

        return HTML(string=document).write_pdf()
    except Exception:  # noqa: BLE001
        pass

    # Fallback: ReportLab with a simple platypus flow.
    try:
        from reportlab.lib.pagesizes import A4
        from reportlab.lib.styles import getSampleStyleSheet
        from reportlab.platypus import Paragraph, SimpleDocTemplate, Spacer

        buffer = io.BytesIO()
        doc = SimpleDocTemplate(buffer, pagesize=A4, title=title)
        styles = getSampleStyleSheet()
        flow = [Paragraph(_escape(title), styles["Title"]), Spacer(1, 12)]
        for block in markdown.split("\n\n"):
            cleaned = _escape(block.strip())
            if not cleaned:
                continue
            style = styles["Heading2"] if block.strip().startswith("#") else styles["BodyText"]
            flow.append(Paragraph(cleaned.lstrip("# "), style))
            flow.append(Spacer(1, 8))
        doc.build(flow)
        return buffer.getvalue()
    except Exception:  # noqa: BLE001
        return b""


# ─────────────────────────────────────────────────────────────── md → html ──


def _markdown_to_html(markdown: str) -> str:
    """Small, dependency-free markdown renderer for the PDF path."""
    import re

    blocks = re.split(r"\n{2,}", markdown.strip())
    html_parts: list[str] = []
    in_code = False
    code_buffer: list[str] = []
    list_buffer: list[str] = []
    list_tag = "ul"

    def flush_list() -> None:
        nonlocal list_buffer
        if list_buffer:
            html_parts.append(f"<{list_tag}>" + "".join(list_buffer) + f"</{list_tag}>")
            list_buffer = []

    for block in blocks:
        lines = block.split("\n")

        # Fenced code
        if block.strip().startswith("```"):
            if in_code:
                html_parts.append("<pre><code>" + _escape("\n".join(code_buffer)) + "</code></pre>")
                code_buffer = []
                in_code = False
            else:
                flush_list()
                in_code = True
                code_buffer = lines[1:]
            continue
        if in_code:
            code_buffer.extend(lines)
            continue

        stripped = block.strip()

        # Heading
        heading = re.match(r"^(#{1,6})\s+(.*)$", stripped)
        if heading:
            flush_list()
            level = len(heading.group(1))
            html_parts.append(f"<h{level}>{_inline(heading.group(2))}</h{level}>")
            continue

        # Table
        if stripped.startswith("|") and "|" in stripped:
            flush_list()
            rows = [line for line in lines if line.strip().startswith("|")]
            if len(rows) >= 2:
                header = [cell.strip() for cell in rows[0].strip("|").split("|")]
                body = rows[2:] if set(rows[1].replace("|", "").replace("-", "").replace(":", "").strip()) == set() else rows[1:]
                table = "<table><thead><tr>" + "".join(f"<th>{_inline(c)}</th>" for c in header) + "</tr></thead><tbody>"
                for row in body:
                    cells = [cell.strip() for cell in row.strip("|").split("|")]
                    table += "<tr>" + "".join(f"<td>{_inline(c)}</td>" for c in cells) + "</tr>"
                table += "</tbody></table>"
                html_parts.append(table)
                continue

        # Lists
        bullet = re.match(r"^[\-\*•]\s+(.*)$", stripped)
        ordered = re.match(r"^\d+\.\s+(.*)$", stripped)
        if bullet or ordered:
            tag = "ul" if bullet else "ol"
            if list_buffer and tag != list_tag:
                flush_list()
            list_tag = tag
            list_buffer.append(f"<li>{_inline((bullet or ordered).group(1))}</li>")
            continue

        flush_list()

        # Quote
        if stripped.startswith(">"):
            html_parts.append("<blockquote>" + _inline(stripped.lstrip("> ")) + "</blockquote>")
            continue

        # Rule
        if stripped in {"---", "***", "___"}:
            html_parts.append("<hr/>")
            continue

        html_parts.append("<p>" + _inline(" ".join(line.strip() for line in lines)) + "</p>")

    if in_code and code_buffer:
        html_parts.append("<pre><code>" + _escape("\n".join(code_buffer)) + "</code></pre>")
    flush_list()
    return "\n".join(html_parts)


def _inline(text: str) -> str:
    import re

    escaped = _escape(text)
    escaped = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", escaped)
    escaped = re.sub(r"(?<!\*)\*(?!\*)([^*]+)\*(?!\*)", r"<em>\1</em>", escaped)
    escaped = re.sub(r"`(.+?)`", r"<code>\1</code>", escaped)
    escaped = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", r'<a href="\2">\1</a>', escaped)
    return escaped


def _escape(text: str) -> str:
    return (
        str(text)
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
    )


def _today() -> str:
    from datetime import date

    return date.today().strftime("%d %B %Y")
