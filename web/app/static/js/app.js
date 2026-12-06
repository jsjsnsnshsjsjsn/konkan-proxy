/* ═══════════════════════════════════════════════════════════════════════════
   ApexAgent — browser client
   ───────────────────────────────────────────────────────────────────────────
   The agent loop runs HERE, not on the server.

   Why: the reference deployment can reach PyPI and nothing else, so a model
   call from that process dies in TLS. The browser has real internet, so it
   calls the provider directly. The server keeps the two responsibilities a
   browser cannot have — running tools with a filesystem, and holding the tool
   schemas — and nothing else.

   What that buys:
     · the API key never touches our server; it goes browser → provider
     · no SSE plumbing, no long-lived connections, no proxy buffering to fight
     · the loop is inspectable in devtools when something goes wrong

   The three contracts that must hold:
     1 · every turn ends — the composer is re-enabled in a `finally`
     2 · a denial stops the action, and the model is told, and does not retry
     3 · a tool failure is fed back as a result, never thrown
   ═══════════════════════════════════════════════════════════════════════════ */

(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const STORE = 'apexagent.settings.v2';
  const MAX_STEPS = 12;

  const DEFAULTS = {
    provider: 'google',
    model: 'gemini-3.8-flash',
    apiKey: '',
    baseUrl: '',
    temperature: 0.2,
  };

  const state = {
    running: false,
    cancelled: false,
    toolSchemas: [],
    mutating: [],
    files: [],
    transcript: [],   // [{role, content, toolCalls?}] — the model's view
    spend: 0,
  };

  // ── settings ─────────────────────────────────────────────────────────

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

  // ── helpers ──────────────────────────────────────────────────────────

  function toast(message, kind) {
    const node = document.createElement('div');
    node.className = 'toast' + (kind === 'error' ? ' error' : '');
    node.textContent = message;
    $('toasts').append(node);
    setTimeout(() => node.remove(), 5000);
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

  function scrollDown() {
    const thread = $('thread');
    const nearBottom = thread.scrollHeight - thread.scrollTop - thread.clientHeight < 200;
    if (nearBottom) thread.scrollTop = thread.scrollHeight;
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

  // ── transcript rendering ─────────────────────────────────────────────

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
    scrollDown();
    return { wrapper, bubble, body };
  }

  function notice(text, kind) {
    const node = document.createElement('div');
    node.className = 'notice ' + (kind || '');
    node.textContent = text;
    $('thread').append(node);
    scrollDown();
    return node;
  }

  function addToolChip(name, args) {
    const node = document.createElement('div');
    node.className = 'tool';
    node.innerHTML =
      '<span class="spinner"></span>' +
      `<span class="name">${ApexMarkdown.escapeHtml(name)}</span>` +
      '<span class="arg"></span><span class="dur"></span>';

    const hint = args?.query || args?.url || args?.name || args?.code || '';
    if (hint) node.querySelector('.arg').textContent = '· ' + String(hint).slice(0, 60);

    const pre = document.createElement('pre');
    pre.className = 'hidden';
    pre.textContent = JSON.stringify(args || {}, null, 2);
    node.append(pre);

    let open = false;
    node.addEventListener('click', () => {
      open = !open;
      pre.classList.toggle('hidden', !open);
    });

    $('thread').append(node);
    scrollDown();
    return node;
  }

  function settleToolChip(node, payload) {
    if (!node) return;
    node.classList.add(payload.ok ? 'ok' : 'fail');
    node.querySelector('.spinner')?.remove();
    node.querySelector('.dur').textContent =
      payload.duration_ms ? `${(payload.duration_ms / 1000).toFixed(1)}s` : '';

    const pre = node.querySelector('pre');
    if (pre) {
      pre.textContent = (payload.content || payload.error || '(no output)').slice(0, 4000);
    }
  }

  function addArtifact(artifact) {
    const link = document.createElement('a');
    link.className = 'artifact';
    link.href = artifact.url;
    link.setAttribute('download', artifact.name);
    link.innerHTML =
      `<span class="ext">${ext(artifact.name)}</span>` +
      '<span class="info">' +
      `<span class="nm">${ApexMarkdown.escapeHtml(artifact.name)}</span>` +
      `<span class="sz">${bytes(artifact.size_bytes)}</span></span>` +
      '<span class="dl">↓</span>';
    $('thread').append(link);

    state.files = state.files.filter((file) => file.name !== artifact.name);
    state.files.unshift(artifact);
    $('file-count').textContent = String(state.files.length);
    scrollDown();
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
      link.innerHTML =
        `<span class="ext">${ext(artifact.name)}</span>` +
        '<span class="info">' +
        `<span class="nm">${ApexMarkdown.escapeHtml(artifact.name)}</span>` +
        `<span class="sz">${bytes(artifact.size_bytes)}</span></span>` +
        '<span class="dl">↓</span>';
      grid.append(link);
    }
  }

  // ── approval sheet ───────────────────────────────────────────────────

  let pending = null;

  function askApproval(summary, detail, risk) {
    return new Promise((resolve) => {
      pending = { resolve };
      $('approval-summary').textContent = summary;
      $('approval-detail').textContent = detail;
      const note = $('approval-risk');
      note.textContent = risk === 'high'
        ? 'This can change something outside the app. Read it before approving.'
        : 'The agent is paused until you answer.';
      note.className = 'sheet-note' + (risk === 'high' ? ' high' : '');

      $('scrim').classList.remove('hidden');
      $('approval').classList.remove('hidden');
      requestAnimationFrame(() => {
        $('scrim').classList.add('visible');
        $('approval').classList.add('visible');
      });
    });
  }

  function settleApproval(approved) {
    const request = pending;
    if (!request) return;
    pending = null;
    $('scrim').classList.remove('visible');
    $('approval').classList.remove('visible');
    setTimeout(() => {
      $('scrim').classList.add('hidden');
      $('approval').classList.add('hidden');
    }, 240);
    request.resolve(approved);
  }

  $('approve').addEventListener('click', () => settleApproval(true));
  $('deny').addEventListener('click', () => settleApproval(false));
  $('scrim').addEventListener('click', () => settleApproval(false));
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && pending) settleApproval(false);
  });

  // ── tool execution (server) ──────────────────────────────────────────

  async function callTool(call) {
    const response = await fetch('/api/tools', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: call.name, arguments: call.arguments, call_id: call.id || 'call' }),
    });
    if (!response.ok) {
      return {
        call_id: call.id, name: call.name, ok: false,
        content: `ERROR: the tool server returned ${response.status}`,
        artifacts: [], duration_ms: 0,
      };
    }
    const result = await response.json();
    result.call_id = call.id || result.call_id;
    return result;
  }

  // ── the loop ─────────────────────────────────────────────────────────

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
    state.transcript.push({ role: 'user', content: prompt });

    beginTurn();
    let wroteText = false;
    let answer = '';

    try {
      for (let step = 1; step <= MAX_STEPS; step++) {
        if (state.cancelled) break;

        const turn = await ApexProviders.complete({
          provider: settings.provider,
          model: settings.model,
          apiKey: settings.apiKey,
          baseUrl: settings.baseUrl,
          temperature: settings.temperature,
          messages: [{ role: 'system', content: SYSTEM_PROMPT }, ...state.transcript.slice(-40)],
          tools: state.toolSchemas,
          maxTokens: 4096,
        });

        if (turn.text && turn.text.trim()) {
          answer = turn.text.trim();
          const html = ApexMarkdown.renderMessage(answer);
          reply.body.innerHTML = html.html;
          reply.bubble.setAttribute('dir', html.dir);
          wroteText = true;
        }

        if (!turn.toolCalls || !turn.toolCalls.length) {
          state.transcript.push({ role: 'assistant', content: answer });
          break;
        }

        reply.bubble.querySelector('.thinking')?.remove();

        const calls = turn.toolCalls.map((call, index) => ({
          ...call,
          id: call.id || `call_${step}_${index}`,
        }));

        state.transcript.push({
          role: 'assistant',
          content: turn.text || '',
          toolCalls: calls,
        });

        for (const call of calls) {
          if (state.cancelled) break;

          if (state.mutating.includes(call.name) && !$('auto-approve').checked) {
            const approved = await askApproval(
              call.name === 'browse' ? 'Open a website and interact with it' : `Run ${call.name}`,
              JSON.stringify(call.arguments, null, 2).slice(0, 1200),
              'high'
            );
            if (!approved) {
              state.transcript.push({
                role: 'tool',
                toolCallId: call.id,
                name: call.name,
                content: 'The user denied this action. Do not retry it — explain the alternative.',
              });
              toast('Denied.');
              continue;
            }
          }

          const chip = addToolChip(call.name, call.arguments);
          let result;
          try {
            result = await callTool(call);
          } catch (error) {
            result = {
              call_id: call.id, ok: false, artifacts: [], duration_ms: 0,
              content: `ERROR: ${error.message}`,
            };
          }
          settleToolChip(chip, result);

          for (const artifact of result.artifacts || []) addArtifact(artifact);

          state.transcript.push({
            role: 'tool',
            toolCallId: call.id,
            name: call.name,
            content: result.content || result.error || '(no output)',
          });
        }
      }

      if (state.cancelled) notice('Stopped.', 'info');

    } catch (error) {
      reply.bubble.querySelector('.thinking')?.remove();
      notice(error.message, 'error');
    } finally {
      endTurn();
      reply.bubble.querySelector('.thinking')?.remove();
      if (!wroteText) {
        reply.body.innerHTML =
          '<p class="muted">No answer. Check Settings — Test key will say exactly what is wrong.</p>';
      }
    }
  }

  const SYSTEM_PROMPT = `You are ApexAgent, an autonomous engineer that finishes work instead of describing it.

## How you operate
You have tools. Use them. A claim you could have verified with a tool is a lie.

1. Understand the ask. If genuinely ambiguous, ask one short question. Otherwise act.
2. Search before you claim. Anything current or numeric: web_search, then fetch_url.
   Cite sources inline as [title](url).
3. Compute, do not estimate. Use run_python for arithmetic and data.
4. Write real files with create_file (make_archive for bundles). A code block in chat
   is not a deliverable.
5. Check your own work. If a tool errors, read it and fix the call. Never repeat an
   identical failing call.
6. Be honest about limits. If a tool is unavailable, say which one and why.

## Answer style
- Lead with the result. No preamble.
- Match the user's language. Kurdish Sorani users write Sorani — answer in Sorani.
- Long answers get short ## headings, tight bullets, and a citation trail.
- Never invent a URL, price, or statistic. If you did not check it, say so.`;

  function beginTurn() {
    state.running = true;
    state.cancelled = false;
    $('send').classList.add('hidden');
    $('stop').classList.remove('hidden');
    $('prompt').disabled = true;
  }

  function endTurn() {
    state.running = false;
    $('send').classList.remove('hidden');
    $('stop').classList.add('hidden');
    $('prompt').disabled = false;
    $('prompt').focus();
  }

  $('stop').addEventListener('click', () => {
    state.cancelled = true;
    endTurn();
    toast('Stopped.');
  });

  // ── wiring ───────────────────────────────────────────────────────────

  $('send').addEventListener('click', send);
  $('new-chat').addEventListener('click', () => location.reload());

  $('prompt').addEventListener('keydown', (event) => {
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

  // ── settings UI ──────────────────────────────────────────────────────

  function currentSettings() {
    return {
      provider: $('provider').value,
      model: $('model').value.trim() || 'gemini-3.8-flash',
      apiKey: $('api-key').value.trim(),
      baseUrl: $('base-url').value.trim(),
      temperature: Number($('temperature').value),
    };
  }

  function paintSettings() {
    const settings = loadSettings();
    $('provider').value = settings.provider;
    $('model').value = settings.model;
    $('api-key').value = settings.apiKey;
    $('base-url').value = settings.baseUrl;
    $('temperature').value = settings.temperature;
    $('temp-out').textContent = settings.temperature;
    $('base-url-field').hidden = !['custom', 'deepseek'].includes(settings.provider);
  }

  function showKeyResult(kind, html) {
    const box = $('key-result');
    box.className = 'key-result ' + kind;
    box.innerHTML = html;
    box.classList.remove('hidden');
  }

  $('provider').addEventListener('change', () => {
    const provider = $('provider').value;
    $('base-url-field').hidden = !['custom', 'deepseek'].includes(provider);
    const first = { google: 'gemini-3.8-flash', anthropic: 'claude-sonnet-4-20250514',
                    openai: 'gpt-4o-mini', deepseek: 'deepseek-chat' }[provider];
    if (first) $('model').value = first;
  });

  $('temperature').addEventListener('input', (event) => {
    $('temp-out').textContent = event.target.value;
  });

  $('save-settings').addEventListener('click', () => {
    saveSettings(currentSettings());
    toast('Saved in this browser.');
    checkStatus();
  });

  $('clear-settings').addEventListener('click', () => {
    localStorage.removeItem(STORE);
    paintSettings();
    toast('Cleared.');
  });

  // Test key — the browser calls the provider, so this proves the real path.
  $('test-key').addEventListener('click', async () => {
    const settings = currentSettings();
    if (!settings.apiKey) return showKeyResult('bad', 'No key entered.');

    showKeyResult('', 'Testing from this browser…');
    try {
      const started = performance.now();
      const turn = await ApexProviders.complete({
        ...settings,
        messages: [{ role: 'user', content: 'Reply with the single word: ready' }],
        tools: [],
        maxTokens: 16,
      });
      const ms = Math.round(performance.now() - started);
      showKeyResult('ok',
        `<b>Works.</b> ${ApexMarkdown.escapeHtml(settings.provider)} · ` +
        `${ApexMarkdown.escapeHtml(settings.model)} — ${ms} ms` +
        (turn.text ? `<br>replied: “${ApexMarkdown.escapeHtml(turn.text.trim().slice(0, 60))}”` : ''));
    } catch (error) {
      showKeyResult('bad', `<b>Failed.</b> ${ApexMarkdown.escapeHtml(error.message)}`);
    }
  });

  // List models — asks the provider what this key can actually use.
  $('refresh-models').addEventListener('click', async () => {
    const settings = currentSettings();
    if (!settings.apiKey) return showKeyResult('bad', 'No key entered.');

    showKeyResult('', 'Asking the provider…');
    try {
      const models = await ApexProviders.listModels(settings);
      const list = $('model-list');
      list.innerHTML = '';
      for (const name of models) {
        const option = document.createElement('option');
        option.value = name;
        list.append(option);
      }
      const preferred = models.find((m) => m.includes('flash') && !m.includes('lite')) || models[0];
      showKeyResult('ok',
        `<b>${models.length} models.</b> Type in Model and pick one — e.g. ` +
        `<b>${ApexMarkdown.escapeHtml(preferred || '')}</b>`);
    } catch (error) {
      showKeyResult('bad', ApexMarkdown.escapeHtml(error.message));
    }
  });

  $('forget').addEventListener('click', async () => {
    try {
      const response = await fetch('/api/memory', { method: 'DELETE' });
      const body = await response.json();
      toast(`Forgot ${body.removed} item(s).`);
    } catch {
      toast('Could not reach the server.', 'error');
    }
  });

  // ── status ───────────────────────────────────────────────────────────

  async function checkStatus() {
    try {
      const [statusResponse, toolsResponse] = await Promise.all([
        fetch('/api/status'),
        fetch('/api/tools/list'),
      ]);
      const info = await statusResponse.json();
      const schema = await toolsResponse.json();

      state.toolSchemas = schema.tools || [];
      state.mutating = schema.mutating || [];

      $('status-dot').className = 'dot ok';
      $('status-text').textContent = `${info.tools.length} tools ready`;

      const facts = $('facts');
      facts.innerHTML = '';
      const rows = [
        ['Tools', info.tools.join(', ')],
        ['Model calls', 'this browser → provider (key never reaches the server)'],
        ['Execution backend', info.backend_configured
          ? info.backend_url
          : 'not configured — run_python and browse unavailable'],
        ['Files', String(info.files)],
        ['Memory', info.memory.available ? `${info.memory.facts} remembered` : 'unavailable'],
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
        : 'Memory store is not writable here.';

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
