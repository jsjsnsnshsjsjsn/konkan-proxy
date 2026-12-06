/* ═══════════════════════════════════════════════════════════════════════════
   Provider calls, from the browser
   ───────────────────────────────────────────────────────────────────────────
   Why the model call happens here and not on the server:

   The reference deployment runs in a sandbox that can reach PyPI and nothing
   else. A request to generativelanguage.googleapis.com from that container dies
   in TLS before it leaves:

       network error: TLS/SSL connection has been closed (EOF)

   The *user's browser* has normal internet, so it makes the call. Three
   consequences, all of them good:

   · The API key never travels over the network to our server at all. It goes
     from the browser straight to the provider, which is the strongest thing we
     can say about it.
   · A self-hosted deployment behind a restricted egress still works.
   · There is no provider SDK and no server-side state.

   The cost: the provider must allow CORS. Google's Gemini API does. OpenAI's
   does not — so when a browser call is blocked by CORS we can retry through
   /api/proxy in main.py, which is only useful when the server *does* have
   egress.
   ═══════════════════════════════════════════════════════════════════════════ */

(function (global) {
  'use strict';

  const ENDPOINTS = {
    openai: 'https://api.openai.com/v1/chat/completions',
    anthropic: 'https://api.anthropic.com/v1/messages',
    google: 'https://generativelanguage.googleapis.com/v1beta/models',
  };

  /** Strips `models/` and adds the `gemini-` prefix when it is missing. */
  function geminiModel(model) {
    let name = (model || '').trim();
    if (name.startsWith('models/')) name = name.slice(7);
    if (name && !name.startsWith('gemini')) name = 'gemini-' + name.replace(/^-+/, '');
    return name || 'gemini-3.8-flash';
  }

  /** Reads a provider error body into one honest sentence. */
  function explain(status, body, provider, model) {
    const text = typeof body === 'string' ? body : JSON.stringify(body || {});
    const lower = text.toLowerCase();

    if (status === 400 && lower.includes('api key')) {
      return 'The key was rejected (400). In AI Studio the list shows a masked key — open the key and use Copy key.';
    }
    if (status === 401 || status === 403) {
      return `The key was refused (${status}). Check it is active and that the API is enabled for its project.`;
    }
    if (status === 404) {
      return `Model "${model}" was not found (404). Use the ↻ button to list the models this key can use.`;
    }
    if (status === 429) {
      return 'Rate limited (429). Wait a moment, or check the quota for this project.';
    }
    if (status >= 500) {
      return `The provider is having trouble (${status}). Try again shortly.`;
    }

    // Provider-specific message extraction, in order of usefulness.
    try {
      const parsed = typeof body === 'string' ? JSON.parse(body) : body;
      const message =
        (parsed?.error && (parsed.error.message || parsed.error)) ||
        parsed?.message;
      if (message) return String(message);
    } catch { /* not JSON */ }

    return `${provider} returned ${status}: ${text.slice(0, 240)}`;
  }

  /** A single non-streaming completion. Returns { text, toolCalls, usage }. */
  async function complete({ provider, model, apiKey, baseUrl, messages, tools, maxTokens, temperature }) {
    const key = (apiKey || '').trim();
    if (!key) throw new Error('No API key — open Settings and paste one.');

    if (provider === 'google' || provider === 'gemini') {
      return gemini({ model, apiKey: key, messages, tools, maxTokens, temperature });
    }
    if (provider === 'anthropic') {
      return anthropic({ model, apiKey: key, baseUrl, messages, tools, maxTokens, temperature });
    }
    return openaiLike({ provider, model, apiKey: key, baseUrl, messages, tools, maxTokens, temperature });
  }

  // ── Gemini ───────────────────────────────────────────────────────────

  async function gemini({ model, apiKey, messages, tools, maxTokens, temperature }) {
    const name = geminiModel(model);
    const url = `${ENDPOINTS.google}/${name}:generateContent`;

    const system = messages.filter((m) => m.role === 'system').map((m) => m.content).join('\n\n');
    const contents = [];

    for (const message of messages) {
      if (message.role === 'system') continue;

      if (message.role === 'tool') {
        contents.push({
          role: 'user',
          parts: [{
            functionResponse: {
              name: message.name || 'tool',
              response: { result: message.content },
            },
          }],
        });
        continue;
      }

      if (message.role === 'assistant' && message.toolCalls && message.toolCalls.length) {
        const parts = [];
        if (message.content) parts.push({ text: message.content });
        for (const call of message.toolCalls) {
          parts.push({ functionCall: { name: call.name, args: call.arguments || {} } });
        }
        contents.push({ role: 'model', parts });
        continue;
      }

      contents.push({
        role: message.role === 'assistant' ? 'model' : 'user',
        parts: [{ text: message.content || '' }],
      });
    }

    const payload = {
      contents,
      generationConfig: {
        temperature: Number(temperature ?? 0.2),
        maxOutputTokens: Number(maxTokens || 4096),
      },
    };
    if (system) payload.systemInstruction = { parts: [{ text: system }] };
    if (tools && tools.length) {
      payload.tools = [{ functionDeclarations: tools.map(geminiTool) }];
      payload.toolConfig = { functionCallingConfig: { mode: 'AUTO' } };
    }

    // Exactly one credential, in x-goog-api-key. Adding Authorization: Bearer
    // alongside it makes Google's front end treat the API key as an OAuth
    // token and answer 401 ACCESS_TOKEN_TYPE_UNSUPPORTED — the key is fine,
    // the request is malformed. AI Studio only issues "AQ." auth keys now,
    // so this path has to be exactly right.
    const response = await fetch(url, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      },
      body: JSON.stringify(payload),
    });

    const body = await response.json().catch(() => ({}));
    if (!response.ok) {
      throw new Error(explain(response.status, body, 'Gemini', name));
    }

    const candidate = (body.candidates || [])[0];
    if (!candidate) {
      const blocked = body.promptFeedback?.blockReason;
      throw new Error(blocked ? `Gemini blocked the prompt (${blocked}).` : 'Gemini returned no candidates.');
    }

    const textParts = [];
    const toolCalls = [];
    for (const part of candidate.content?.parts || []) {
      if (part.text) textParts.push(part.text);
      if (part.functionCall) {
        toolCalls.push({
          name: part.functionCall.name,
          arguments: part.functionCall.args || {},
        });
      }
    }

    const usage = body.usageMetadata || {};
    return {
      text: textParts.join(''),
      toolCalls,
      usage: {
        prompt_tokens: usage.promptTokenCount || 0,
        completion_tokens: usage.candidatesTokenCount || 0,
      },
    };
  }

  /** Gemini rejects JSON-Schema keywords it does not model. */
  function geminiTool(tool) {
    const schema = tool.parameters || {};
    const properties = {};
    for (const [key, spec] of Object.entries(schema.properties || {})) {
      const cleaned = { type: String(spec.type || 'string').toUpperCase() };
      if (spec.description) cleaned.description = spec.description;
      if (spec.items) cleaned.items = { type: String(spec.items.type || 'string').toUpperCase() };
      properties[key] = cleaned;
    }
    return {
      name: tool.name,
      description: tool.description || '',
      parameters: { type: 'OBJECT', properties, required: schema.required || [] },
    };
  }

  // ── Anthropic ────────────────────────────────────────────────────────

  async function anthropic({ model, apiKey, baseUrl, messages, tools, maxTokens, temperature }) {
    const base = (baseUrl || 'https://api.anthropic.com/v1').replace(/\/$/, '');

    const system = messages.filter((m) => m.role === 'system').map((m) => m.content).join('\n\n');
    const turns = [];

    for (const message of messages) {
      if (message.role === 'system') continue;

      if (message.role === 'tool') {
        turns.push({
          role: 'user',
          content: [{
            type: 'tool_result',
            tool_use_id: message.toolCallId || '',
            content: message.content,
          }],
        });
        continue;
      }

      if (message.role === 'assistant' && message.toolCalls && message.toolCalls.length) {
        const blocks = [];
        if (message.content) blocks.push({ type: 'text', text: message.content });
        for (const call of message.toolCalls) {
          blocks.push({
            type: 'tool_use',
            id: call.id,
            name: call.name,
            input: call.arguments || {},
          });
        }
        turns.push({ role: 'assistant', content: blocks });
        continue;
      }

      turns.push({ role: message.role === 'assistant' ? 'assistant' : 'user', content: message.content || '' });
    }

    // Anthropic needs strictly alternating roles; merge consecutive ones.
    const merged = [];
    for (const turn of turns) {
      if (merged.length && merged[merged.length - 1].role === turn.role) {
        const previous = merged[merged.length - 1];
        previous.content = [].concat(
          typeof previous.content === 'string' ? [{ type: 'text', text: previous.content }] : previous.content,
          typeof turn.content === 'string' ? [{ type: 'text', text: turn.content }] : turn.content
        );
      } else {
        merged.push(turn);
      }
    }

    const payload = {
      model,
      max_tokens: Number(maxTokens || 4096),
      temperature: Number(temperature ?? 0.2),
      messages: merged,
    };
    if (system) payload.system = system;
    if (tools && tools.length) {
      payload.tools = tools.map((tool) => ({
        name: tool.name,
        description: tool.description || '',
        input_schema: tool.parameters || { type: 'object', properties: {} },
      }));
    }

    const response = await fetch(`${base}/messages`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01',
        // Required for browser use; harmless server-side.
        'anthropic-dangerous-direct-browser-access': 'true',
      },
      body: JSON.stringify(payload),
    });

    const body = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(explain(response.status, body, 'Anthropic', model));

    const textParts = [];
    const toolCalls = [];
    for (const block of body.content || []) {
      if (block.type === 'text') textParts.push(block.text);
      if (block.type === 'tool_use') {
        toolCalls.push({ name: block.name, arguments: block.input || {}, id: block.id });
      }
    }

    const usage = body.usage || {};
    return {
      text: textParts.join(''),
      toolCalls,
      usage: {
        prompt_tokens: usage.input_tokens || 0,
        completion_tokens: usage.output_tokens || 0,
      },
    };
  }

  // ── OpenAI-compatible ────────────────────────────────────────────────

  async function openaiLike({ provider, model, apiKey, baseUrl, messages, tools, maxTokens, temperature }) {
    const base = (baseUrl || ENDPOINTS.openai.replace('/chat/completions', '')).replace(/\/$/, '');

    const payload = {
      model,
      messages: messages.map((message) => {
        if (message.role === 'tool') {
          return { role: 'tool', tool_call_id: message.toolCallId || '', content: message.content };
        }
        const shaped = { role: message.role, content: message.content || '' };
        if (message.toolCalls && message.toolCalls.length) {
          shaped.tool_calls = message.toolCalls.map((call) => ({
            id: call.id,
            type: 'function',
            function: { name: call.name, arguments: JSON.stringify(call.arguments || {}) },
          }));
        }
        return shaped;
      }),
      temperature: Number(temperature ?? 0.2),
      max_tokens: Number(maxTokens || 4096),
    };
    if (tools && tools.length) {
      payload.tools = tools.map((tool) => ({ type: 'function', function: tool }));
      payload.tool_choice = 'auto';
    }

    const response = await fetch(`${base}/chat/completions`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${apiKey}` },
      body: JSON.stringify(payload),
    });

    const body = await response.json().catch(() => ({}));
    if (!response.ok) {
      if (response.status === 0 || response.type === 'opaque') {
        throw new Error(
          'The browser call was blocked. OpenAI does not allow direct browser requests (CORS) — ' +
          'use Gemini, or self-host where the server can reach the provider.'
        );
      }
      throw new Error(explain(response.status, body, provider, model));
    }

    const choice = (body.choices || [])[0];
    if (!choice) throw new Error('The provider returned no choices.');

    const toolCalls = (choice.message?.tool_calls || []).map((call, index) => ({
      id: call.id || `call_${index}`,
      name: call.function?.name || '',
      arguments: safeJSON(call.function?.arguments),
    }));

    const usage = body.usage || {};
    return {
      text: choice.message?.content || '',
      toolCalls,
      usage: {
        prompt_tokens: usage.prompt_tokens || 0,
        completion_tokens: usage.completion_tokens || 0,
      },
    };
  }

  function safeJSON(raw) {
    if (!raw) return {};
    if (typeof raw === 'object') return raw;
    try {
      const parsed = JSON.parse(raw);
      return parsed && typeof parsed === 'object' ? parsed : {};
    } catch {
      return {};
    }
  }

  /** Lists the models this key can actually use. */
  async function listModels({ provider, apiKey, baseUrl }) {
    const key = (apiKey || '').trim();
    if (!key) throw new Error('No key entered.');

    if (provider === 'google' || provider === 'gemini') {
      const response = await fetch(`${ENDPOINTS.google}?pageSize=200`, {
        headers: { 'x-goog-api-key': key },
      });
      const body = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(explain(response.status, body, 'Gemini', ''));
      return (body.models || [])
        .filter((m) => (m.supportedGenerationMethods || []).includes('generateContent'))
        .map((m) => m.name.split('/').pop());
    }

    if (provider === 'anthropic') {
      const base = (baseUrl || 'https://api.anthropic.com/v1').replace(/\/$/, '');
      const response = await fetch(`${base}/models`, {
        headers: {
          'x-api-key': key,
          'anthropic-version': '2023-06-01',
          'anthropic-dangerous-direct-browser-access': 'true',
        },
      });
      const body = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(explain(response.status, body, 'Anthropic', ''));
      return (body.data || []).map((m) => m.id);
    }

    const base = (baseUrl || ENDPOINTS.openai.replace('/chat/completions', '')).replace(/\/$/, '');
    const response = await fetch(`${base}/models`, { headers: { Authorization: `Bearer ${key}` } });
    const body = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(explain(response.status, body, provider, ''));
    return (body.data || []).map((m) => m.id).sort();
  }

  global.ApexProviders = { complete, listModels, geminiModel };
})(window);
