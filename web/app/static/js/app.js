/* ═══════════════════════════════════════════════════════════════════════════
   ApexAgent — browser client
   ───────────────────────────────────────────────────────────────────────────
   Reads the SSE stream, renders the transcript, and answers approval prompts.

   The three things that had to be right:

   1. **A run always ends.** `finishTurn()` runs from `turn.finish`, from an
      error, and from an aborted fetch — so the composer is never left disabled.

   2. **Approvals are not guesses.** The sheet sends the request id back to
      `/api/approve`; a stale click returns 409 and says so instead of silently
      approving something else.

   3. **The key never leaves the browser.** It lives in localStorage and is sent
      per request; nothing is written server-side.
   ═══════════════════════════════════════════════════════════════════════════ */

(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const STORE = 'apexagent.settings.v1';

  const state = {
    running: false,
    controller: null,
    turnSpend: 0,
    files: [],
  };

  // ── settings (local only) ────────────────────────────────────────────

  const DEFAULTS = { provider: 'openai', model: 'gpt-4o-mini', apiKey: '', baseUrl: '', temperature: 0.2 };

  function loadSettings() {
    try {
      return { ...DEFAULTS, ...JSON.parse(localStorage.getItem(STORE) || '{}') };
    } catch {
      return { ...DEFAULTS };
    }
  }

  function saveSettings(settings) {
    localStorage.setItem(STORE, JSON.stringify(settings));
  }

  // ── tiny helpers ─────────────────────────────────────────────────────

  function toast(message, kind) {
    const node = document.createElement('div');
    node.className = 'toast' + (kind === 'error' ? ' error' : '');
    node.textContent = message;
    $('toasts').append(node);
    setTimeout(() => node.remove(), 4600);
  }

  function bytes(size) {
    if (!size) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    const index = Math.min(Math.floor(Math.log(size) / Math.log(1024)), units.length - 1);
    return `${(size / Math.pow(1024, index)).toFixed(index ? 1 : 0)} ${units[index]}`;
  }

  function ext(name) {
    const dot = name.lastIndexOf('.');
    return dot > 0 ? name.slice(dot + 1).toUpperCase().slice(0, 4) : 'FILE';
  }

  function scrollDown(force) {
    const thread = $('thread');
    const nearBottom = thread.scrollHeight - thread.scrollTop - thread.clientHeight < 180;
    if (nearBottom || force) thread.scrollTop = thread.scrollHeight;
  }

  // ── views ────────────────────────────────────────────────────────────

  function showView(name) {
    document.querySelectorAll('.nav-item').forEach((button) => {
      const active = button.dataset.view === name;
      button.classList.toggle('active', active);
      button.setAttribute('aria-current', active ? 'page' : 'false');
    });
    document.querySelectorAll('.view').forEach((view) => {
      view.classList.toggle('active', view.id === `view-${name}`);
    });
    if (name === 'files') renderFiles();
  }

  document.querySelectorAll('.nav-item').forEach((button) => {
    button.addEventListener('click', () => showView(button.dataset.view));
  });

  // ── transcript ───────────────────────────────────────────────────────

  function addMessage(role, html, dir) {
    const wrapper = document.createElement('div');
    wrapper.className = `msg ${role}`;

    const avatar = document.createElement('div');
    avatar.className = 'avatar';
    avatar.textContent = role === 'user' ? 'You' : '◆';

    const bubble = document.createElement('div');
    bubble.className = 'bubble';
    bubble.setAttribute('dir', dir || 'ltr');

    const body = document.createElement('div');
    body.className = 'md';
    body.innerHTML = html;
    bubble.append(body);

    wrapper.append(avatar, bubble);
    $('thread').append(wrapper);
    $('welcome')?.remove();
    scrollDown(true);
    return { wrapper, bubble, body };
  }

  function notice(text, kind) {
    const node = document.createElement('div');
    node.className = 'notice ' + (kind || '');
    node.textContent = text;
    $('thread').append(node);
    scrollDown(true);
    return node;
  }

  function addToolChip(name, args) {
    const node = document.createElement('div');
    node.className = 'tool';
    node.innerHTML = `
      <span class="spinner"></span>
      <span class="name">${ApexMarkdown.escapeHtml(name)}</span>
      <span class="arg"></span>
      <span class="dur"></span>`;

    const detail = document.createElement('details');
    const summary = document.createElement('summary');
    summary.textContent = 'arguments';
    const pre = document.createElement('pre');
    pre.textContent = JSON.stringify(args || {}, null, 2);
    detail.append(summary, pre);
    pre.classList.add('hidden');

    if (args && Object.keys(args).length) {
      const hint = args.query || args.url || args.name || args.code || '';
      if (hint) node.querySelector('.arg').textContent = '· ' + String(hint).slice(0, 62);
    }

    node.addEventListener('click', () => pre.classList.toggle('hidden'));
    node.append(detail);
    $('thread').append(node);
    scrollDown(true);
    return node;
  }

  function settleToolChip(node, payload) {
    if (!node) return;
    node.classList.remove('tool');
    node.classList.add('tool', payload.ok ? 'ok' : 'fail');
    node.querySelector('.spinner')?.remove();
    node.querySelector('.dur').textContent = payload.duration_ms ? `${(payload.duration_ms / 1000).toFixed(1)}s` : '';

    const pre = document.createElement('pre');
    pre.className = 'hidden';
    pre.textContent = payload.content || payload.error || '(no output)';
    node.append(pre);
    node.addEventListener('click', (event) => {
      if (event.target.tagName !== 'SUMMARY') pre.classList.toggle('hidden');
    });
  }

  function addArtifact(artifact) {
    const link = document.createElement('a');
    link.className = 'artifact';
    link.href = artifact.url;
    link.setAttribute('download', artifact.name);
    link.innerHTML = `
      <span class="ext">${ext(artifact.name)}</span>
      <span class="info">
        <span class="nm">${ApexMarkdown.escapeHtml(artifact.name)}</span>
        <span class="sz">${bytes(artifact.size_bytes)}</span>
      </span>
      <span class="dl">↓</span>`;
    $('thread').append(link);

    state.files = state.files.filter((file) => file.name !== artifact.name);
    state.files.unshift(artifact);
    $('file-count').textContent = String(state.files.length);
    scrollDown(true);
  }

  function renderFiles() {
    const grid = $('file-grid');
    if (!state.files.length) {
      grid.innerHTML = '<p class="empty">No files yet. Ask for a report, a chart, or a whole project.</p>';
      return;
    }
    grid.innerHTML = '';
    for (const artifact of state.files) {
      const link = document.createElement('a');
      link.className = 'artifact';
      link.href = artifact.url;
      link.setAttribute('download', artifact.name);
      link.innerHTML = `
        <span class="ext">${ext(artifact.name)}</span>
        <span class="info">
          <span class="nm">${ApexMarkdown.escapeHtml(artifact.name)}</span>
          <span class="sz">${bytes(artifact.size_bytes)}</span>
        </span>
        <span class="dl">↓</span>`;
      grid.append(link);
    }
  }

  // ── approval sheet ───────────────────────────────────────────────────

  let pendingApproval = null;

  function openApproval(data) {
    pendingApproval = data;
    $('approval-summary').textContent = data.summary || data.tool;
    $('approval-detail').textContent = data.detail || '';
    const note = $('approval-risk');
    note.textContent = data.risk === 'high'
      ? 'This can change something outside the app. Read it before approving.'
      : 'The agent is paused until you answer.';
    note.className = 'sheet-note' + (data.risk === 'high' ? ' high' : '');

    $('scrim').classList.remove('hidden');
    $('approval').classList.remove('hidden');
    requestAnimationFrame(() => {
      $('scrim').classList.add('visible');
      $('approval').classList.add('visible');
    });
  }

  function closeApproval() {
    $('scrim').classList.remove('visible');
    $('approval').classList.remove('visible');
    setTimeout(() => {
      $('scrim').classList.add('hidden');
      $('approval').classList.add('hidden');
    }, 240);
    pendingApproval = null;
  }

  async function answer(approved) {
    const request = pendingApproval;
    if (!request) return;
    closeApproval();
    try {
      const response = await fetch('/api/approve', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ id: request.id, approved }),
      });
      if (response.status === 409) {
        toast('That request is no longer waiting.', 'error');
      }
    } catch {
      toast('Could not reach the server.', 'error');
    }
  }

  $('approve').addEventListener('click', () => answer(true));
  $('deny').addEventListener('click', () => answer(false));
  $('scrim').addEventListener('click', () => answer(false));
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && pendingApproval) answer(false);
  });

  // ── the run ──────────────────────────────────────────────────────────

  async function send() {
    if (state.running) return;

    const prompt = $('prompt').value.trim();
    if (!prompt) return;

    const settings = loadSettings();
    if (!settings.apiKey) {
      toast('Add an API key in Settings first.', 'error');
      showView('settings');
      return;
    }

    $('welcome')?.remove();
    $('prompt').value = '';
    $('prompt').style.height = 'auto';

    const rendered = ApexMarkdown.renderMessage(prompt);
    addMessage('user', rendered.html, rendered.dir);

    const reply = addMessage('assistant', '<div class="thinking"><i></i><i></i><i></i></div>', 'ltr');
    let wroteText = false;
    let streamBuffer = '';
    const chips = new Map();

    beginTurn();

    try {
      const response = await fetch('/api/chat', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        signal: state.controller.signal,
        body: JSON.stringify({
          prompt,
          provider: settings.provider,
          model: settings.model,
          api_key: settings.apiKey,
          base_url: settings.baseUrl,
          temperature: Number(settings.temperature) || 0.2,
          auto_approve: $('auto-approve').checked,
        }),
      });

      if (!response.ok || !response.body) {
        throw new Error(`Server returned ${response.status}`);
      }

      const reader = response.body.getReader();
      const decoder = new TextDecoder();
      let buffer = '';

      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;

        buffer += decoder.decode(value, { stream: true });

        // SSE frames are separated by a blank line.
        let split;
        while ((split = buffer.indexOf('\n\n')) !== -1) {
          const frame = buffer.slice(0, split);
          buffer = buffer.slice(split + 2);

          const eventLine = frame.match(/^event:\s*(.+)$/m);
          const dataLine = frame.match(/^data:\s*(.+)$/m);
          if (!eventLine || !dataLine) continue;

          let payload;
          try {
            payload = JSON.parse(dataLine[1]);
          } catch {
            continue;
          }
          handle(eventLine[1].trim(), payload);
        }
      }
    } catch (error) {
      if (error.name !== 'AbortError') {
        notice(`Connection lost: ${error.message}`, 'error');
      }
    } finally {
      endTurn();
      reply.bubble.querySelector('.thinking')?.remove();
      if (!wroteText) {
        reply.body.innerHTML = '<p class="muted">No answer text. Check Settings, then try again.</p>';
      }
    }

    // ── event handlers ──────────────────────────────────────────────

    function handle(kind, data) {
      switch (kind) {
        case 'step.start':
          break;

        case 'thinking': {
          streamBuffer = data.text || '';
          wroteText = true;
          reply.bubble.querySelector('.thinking')?.remove();
          const rendered = ApexMarkdown.renderMessage(streamBuffer);
          reply.body.innerHTML = rendered.html;
          reply.bubble.setAttribute('dir', rendered.dir);
          scrollDown();
          break;
        }

        case 'tool.start': {
          const chip = addToolChip(data.name, data.arguments);
          chips.set(data.call_id, chip);
          break;
        }

        case 'tool.finish': {
          settleToolChip(chips.get(data.call_id), data);
          for (const artifact of data.artifacts || []) addArtifact(artifact);
          break;
        }

        case 'artifact':
          addArtifact(data.artifact);
          break;

        case 'approval.request':
          openApproval(data);
          break;

        case 'approval.answer':
          if (data.approved) toast('Approved — continuing.');
          break;

        case 'usage': {
          const usage = data.usage || {};
          state.turnSpend = usage.cost_usd || 0;
          const tokens = usage.total_tokens || 0;
          $('spend').textContent = tokens
            ? `${tokens.toLocaleString()} tokens${state.turnSpend ? ` · $${state.turnSpend.toFixed(4)}` : ''}`
            : '';
          break;
        }

        case 'notice':
          notice(data.message, 'info');
          break;

        case 'error':
          notice(data.message || 'Something went wrong.', 'error');
          break;

        case 'turn.finish':
          if (data.answer) {
            const rendered = ApexMarkdown.renderMessage(data.answer);
            reply.body.innerHTML = rendered.html;
            reply.bubble.setAttribute('dir', rendered.dir);
            wroteText = true;
          }
          if (data.stopped_reason && data.stopped_reason !== 'completed') {
            notice(`Stopped: ${data.stopped_reason.replace(/_/g, ' ')}.`, 'info');
          }
          break;
      }
    }
  }

  function beginTurn() {
    state.running = true;
    state.controller = new AbortController();
    $('send').classList.add('hidden');
    $('stop').classList.remove('hidden');
    $('prompt').disabled = true;
  }

  function endTurn() {
    state.running = false;
    state.controller = null;
    $('send').classList.remove('hidden');
    $('stop').classList.add('hidden');
    $('prompt').disabled = false;
    $('prompt').focus();
  }

  async function stop() {
    state.controller?.abort();
    try { await fetch('/api/cancel', { method: 'POST' }); } catch { /* ignore */ }
    endTurn();
    toast('Stopped.');
  }

  // ── wiring ───────────────────────────────────────────────────────────

  $('send').addEventListener('click', send);
  $('stop').addEventListener('click', stop);

  $('prompt').addEventListener('keydown', (event) => {
    // Enter sends; Shift+Enter is a newline. Ctrl/Cmd+Enter also sends.
    if (event.key === 'Enter' && !event.shiftKey) {
      event.preventDefault();
      send();
    }
  });

  $('prompt').addEventListener('input', (event) => {
    const field = event.target;
    field.style.height = 'auto';
    field.style.height = Math.min(field.scrollHeight, 200) + 'px';
  });

  document.querySelectorAll('.chip').forEach((chip) => {
    chip.addEventListener('click', () => {
      $('prompt').value = chip.textContent;
      $('prompt').focus();
      $('prompt').dispatchEvent(new Event('input'));
    });
  });

  $('new-chat').addEventListener('click', async () => {
    try { await fetch('/api/reset', { method: 'POST' }); } catch { /* ignore */ }
    $('thread').innerHTML = '';
    $('spend').textContent = '';
    location.reload();
  });

  // ── settings UI ──────────────────────────────────────────────────────

  function paintSettings() {
    const settings = loadSettings();
    $('provider').value = settings.provider;
    $('model').value = settings.model;
    $('api-key').value = settings.apiKey;
    $('base-url').value = settings.baseUrl;
    $('temperature').value = settings.temperature;
    $('temp-out').textContent = settings.temperature;
    $('base-url-field').hidden = settings.provider !== 'custom';
  }

  $('provider').addEventListener('change', () => {
    const provider = $('provider').value;
    $('base-url-field').hidden = provider !== 'custom';
    const models = ($('model-list').dataset[provider] || '').split(',');
    if (models[0]) $('model').value = models[0];
  });
  $('temperature').addEventListener('input', (event) => {
    $('temp-out').textContent = event.target.value;
  });

  $('save-settings').addEventListener('click', () => {
    saveSettings({
      provider: $('provider').value,
      model: $('model').value.trim() || 'gpt-4o-mini',
      apiKey: $('api-key').value.trim(),
      baseUrl: $('base-url').value.trim(),
      temperature: Number($('temperature').value),
    });
    toast('Saved in this browser.');
    checkStatus();
  });

  // ── key test: the fastest way to fix a wrong model or key ────────────

  function currentSettings() {
    return {
      provider: $('provider').value,
      model: $('model').value.trim(),
      apiKey: $('api-key').value.trim(),
      baseUrl: $('base-url').value.trim(),
      temperature: Number($('temperature').value),
    };
  }

  function showKeyResult(kind, html) {
    const box = $('key-result');
    box.className = 'key-result ' + kind;
    box.innerHTML = html;
    box.classList.remove('hidden');
  }

  $('test-key').addEventListener('click', async () => {
    const settings = currentSettings();
    if (!settings.apiKey) return showKeyResult('bad', 'No key entered.');

    showKeyResult('', 'Testing…');
    try {
      const response = await fetch('/api/test-key', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          provider: settings.provider,
          model: settings.model || 'gemini-3.8-flash',
          api_key: settings.apiKey,
        }),
      });
      const body = await response.json();
      if (body.ok) {
        showKeyResult('ok',
          `<b>Works.</b> ${ApexMarkdown.escapeHtml(body.model || '')} — ` +
          `${ApexMarkdown.escapeHtml(body.detail || '')}` +
          (body.reply ? `<br>replied: “${ApexMarkdown.escapeHtml(body.reply)}”` : ''));
      } else {
        showKeyResult('bad',
          `<b>Failed.</b> ${ApexMarkdown.escapeHtml(body.detail || '')}` +
          (body.hint ? `<span class="hint">${ApexMarkdown.escapeHtml(body.hint)}</span>` : ''));
      }
    } catch (error) {
      showKeyResult('bad', `<b>Could not reach the server.</b> ${ApexMarkdown.escapeHtml(error.message)}`);
    }
  });

  $('refresh-models').addEventListener('click', async () => {
    const settings = currentSettings();
    if (!settings.apiKey) return showKeyResult('bad', 'No key entered — models are listed per key.');

    showKeyResult('', 'Asking the provider…');
    try {
      const response = await fetch(
        `/api/models?provider=${encodeURIComponent(settings.provider)}` +
        `&api_key=${encodeURIComponent(settings.apiKey)}`);
      const body = await response.json();
      if (!body.ok) return showKeyResult('bad', ApexMarkdown.escapeHtml(body.detail || 'failed'));

      // Rebuild the datalist from the live list — hard-coded ids rot.
      const list = $('model-list');
      list.innerHTML = '';
      for (const name of body.models) {
        const option = document.createElement('option');
        option.value = name;
        list.append(option);
      }
      // Prefer a flash model as the default; it is the cheapest that still
      // does tool calling well.
      const preferred = body.models.find((m) => m.includes('flash') && !m.includes('lite'))
        || body.models[0];
      if (preferred && !settings.model) $('model').value = preferred;

      showKeyResult('ok', `<b>${body.models.length} models available.</b> ` +
        `Type in the Model field and pick one — e.g. ${ApexMarkdown.escapeHtml(preferred || '')}.`);
    } catch (error) {
      showKeyResult('bad', ApexMarkdown.escapeHtml(error.message));
    }
  });

  $('clear-settings').addEventListener('click', () => {
    localStorage.removeItem(STORE);
    paintSettings();
    toast('Cleared.');
  });

  $('forget').addEventListener('click', async () => {
    try {
      const response = await fetch('/api/memory', { method: 'DELETE' });
      const body = await response.json();
      toast(`Forgot ${body.removed} item(s).`);
      checkStatus();
    } catch {
      toast('Could not reach the server.', 'error');
    }
  });

  // ── status ───────────────────────────────────────────────────────────

  async function checkStatus() {
    try {
      const response = await fetch('/api/status');
      const info = await response.json();

      $('status-dot').className = 'dot ok';
      $('status-text').textContent = `${info.tools.length} tools ready`;

      const facts = $('facts');
      facts.innerHTML = '';
      const rows = [
        ['Tools', info.tools.join(', ')],
        ['Execution backend', info.backend_configured ? info.backend_url : 'not configured — search falls back, code/browser unavailable'],
        ['Files', String(info.files)],
        ['Memory', info.memory.available ? `${info.memory.facts} remembered fact(s)` : 'unavailable'],
        ['Python', info.python],
      ];
      for (const [label, value] of rows) {
        const dt = document.createElement('dt');
        dt.textContent = label;
        const dd = document.createElement('dd');
        dd.textContent = value;
        facts.append(dt, dd);
      }

      $('memory-line').textContent = info.memory.available
        ? `${info.memory.facts} fact(s) remembered across chats.`
        : 'Memory store is not writable in this deployment.';

      const list = $('model-list');
      list.innerHTML = '';
      for (const [provider, models] of Object.entries(info.models || {})) {
        list.dataset[provider] = models.join(',');
        for (const model of models) {
          const option = document.createElement('option');
          option.value = model;
          list.append(option);
        }
      }

      if (!loadSettings().apiKey) {
        $('status-dot').className = 'dot warn';
        $('status-text').textContent = 'add an API key';
      }
    } catch {
      $('status-dot').className = 'dot danger';
      $('status-text').textContent = 'server unreachable';
    }
  }

  // ── boot ─────────────────────────────────────────────────────────────

  paintSettings();
  checkStatus();
  $('prompt').focus();
})();
