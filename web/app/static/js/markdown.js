/* ═══════════════════════════════════════════════════════════════════════════
   Markdown → HTML, 2 KB, no dependency
   ───────────────────────────────────────────────────────────────────────────
   A full markdown parser is 30 KB and a supply-chain risk. The agent emits a
   predictable subset — headings, lists, code, tables, links, emphasis — so this
   handles exactly that and escapes everything else.

   Two details that matter for Kurdish:

   · Escaping happens FIRST, on the raw text, before any tag is introduced.
     Otherwise a model writing `<script>` in an answer would execute.
   · Code, inline code and bare URLs are extracted into placeholders before
     RTL-sensitive wrapping, so a URL inside a Sorani sentence keeps its LTR
     order and never gets mirrored.
   ═══════════════════════════════════════════════════════════════════════════ */

(function (global) {
  'use strict';

  const RTL = /[\u0590-\u05FF\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/;

  /** True when the text is predominantly right-to-left. */
  function isRTL(text) {
    const sample = text.slice(0, 1200);
    const rtl = (sample.match(/[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/g) || []).length;
    const ltr = (sample.match(/[A-Za-z]/g) || []).length;
    return rtl > ltr * 0.6;
  }

  function escapeHtml(text) {
    return text
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  /** Only http(s) links survive — `javascript:` in a model answer is a real bug. */
  function safeHref(url) {
    return /^https?:\/\//i.test(url) ? url : '#';
  }

  function render(source) {
    if (!source) return '';

    const blocks = [];
    const inline = [];
    const stash = (list, html) => {
      list.push(html);
      return `\u0000${list.length - 1}\u0000`;
    };

    // ── 1 · fenced code and inline code, protected before anything else ──
    let text = String(source).replace(/\r\n/g, '\n');

    text = text.replace(/```([\w+-]*)\n?([\s\S]*?)```/g, (_m, lang, code) => {
      const label = lang ? `<span class="code-lang">${escapeHtml(lang)}</span>` : '';
      return stash(blocks, `<pre>${label}<code>${escapeHtml(code.replace(/\n$/, ''))}</code></pre>`);
    });

    text = text.replace(/`([^`\n]+)`/g, (_m, code) => stash(inline, `<code>${escapeHtml(code)}</code>`));

    // ── 2 · escape the remainder, then rebuild structure ──
    text = escapeHtml(text);

    // Bare URLs become links, stashed so RTL isolation cannot reorder them.
    text = text.replace(/(^|[\s(])(https?:\/\/[^\s<)]+)/g, (_m, lead, url) =>
      lead + stash(inline, `<a href="${safeHref(url)}" target="_blank" rel="noopener">${url}</a>`));

    // [label](url)
    text = text.replace(/\[([^\]]{1,200})\]\((https?:\/\/[^\s)]+)\)/g, (_m, label, url) =>
      stash(inline, `<a href="${safeHref(url)}" target="_blank" rel="noopener">${label}</a>`));

    text = text
      .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
      .replace(/(^|\W)\*([^*\n]+)\*/g, '$1<em>$2</em>')
      .replace(/(^|\W)_([^_\n]+)_/g, '$1<em>$2</em>');

    // ── 3 · tables ──
    text = text.replace(
      /(^\|.+\|\s*$\n^\|[\s:|-]+\|\s*$\n(?:^\|.*\|\s*$\n?)*)/gm,
      (table) => {
        const rows = table.trim().split('\n');
        const cells = (row) => row.replace(/^\||\|$/g, '').split('|').map((c) => c.trim());
        const head = cells(rows[0]);
        const body = rows.slice(2).map(cells);
        const thead = `<thead><tr>${head.map((c) => `<th>${c}</th>`).join('')}</tr></thead>`;
        const tbody = body.length
          ? `<tbody>${body.map((r) => `<tr>${r.map((c) => `<td>${c}</td>`).join('')}</tr>`).join('')}</tbody>`
          : '';
        return stash(blocks, `<table>${thead}${tbody}</table>`);
      }
    );

    // ── 4 · block structure, line by line ──
    const out = [];
    let listType = null;

    const closeList = () => {
      if (listType) { out.push(`</${listType}>`); listType = null; }
    };

    for (const rawLine of text.split('\n')) {
      const line = rawLine.trimEnd();

      if (!line.trim()) { closeList(); continue; }

      const heading = line.match(/^(#{1,4})\s+(.*)$/);
      if (heading) {
        closeList();
        const level = Math.min(heading[1].length + 1, 4);
        out.push(`<h${level}>${heading[2]}</h${level}>`);
        continue;
      }

      if (/^\s*(-{3,}|\*{3,}|_{3,})\s*$/.test(line)) { closeList(); out.push('<hr>'); continue; }

      const quote = line.match(/^&gt;\s?(.*)$/);
      if (quote) { closeList(); out.push(`<blockquote>${quote[1]}</blockquote>`); continue; }

      const bullet = line.match(/^\s*[-*+]\s+(.*)$/);
      if (bullet) {
        if (listType !== 'ul') { closeList(); out.push('<ul>'); listType = 'ul'; }
        out.push(`<li>${bullet[1]}</li>`);
        continue;
      }

      const numbered = line.match(/^\s*\d+[.)]\s+(.*)$/);
      if (numbered) {
        if (listType !== 'ol') { closeList(); out.push('<ol>'); listType = 'ol'; }
        out.push(`<li>${numbered[1]}</li>`);
        continue;
      }

      closeList();
      // A stashed block (code fence, table) is already block-level; wrapping it
      // in <p> is invalid and breaks the margins around it.
      out.push(/^\u0000\d+\u0000$/.test(line.trim()) ? line.trim() : `<p>${line}</p>`);
    }
    closeList();

    let html = out.join('\n');

    // ── 5 · restore placeholders ──
    html = html.replace(/\u0000(\d+)\u0000/g, (_m, index) => blocks[Number(index)] ?? inline[Number(index)] ?? '');
    html = html.replace(/\u0000(\d+)\u0000/g, (_m, index) => inline[Number(index)] ?? '');

    return html;
  }

  /** Renders a message body, choosing direction from the content itself. */
  function renderMessage(source) {
    const html = render(source);
    const dir = isRTL(source) ? 'rtl' : 'ltr';
    return { html, dir };
  }

  global.ApexMarkdown = { render, renderMessage, isRTL, escapeHtml };
})(window);
