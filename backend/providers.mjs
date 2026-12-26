// Model providers for the agent loop.
//
// Pick one with the MODEL_PROVIDER var in wrangler.toml:
//   openai             OpenAI Responses API (default). Secret: OPENAI_API_KEY
//   anthropic          Claude via the Messages API.  Secret: ANTHROPIC_API_KEY
//   openai-compatible  Any /chat/completions endpoint: OpenRouter, Groq, Together,
//                      Gemini, Cloudflare Workers AI, or Ollama/LM Studio behind a tunnel.
//                      Vars: MODEL_BASE_URL. Secret (if needed): MODEL_API_KEY
// MODEL picks the model; each provider has a sensible default.
//
// Every provider exposes the same small interface, so the agent loop in
// worker.mjs doesn't care which one is running:
//   const session = createModel(env);
//   let turn = await session.start({ system, tools, history, text });
//   turn = await session.next([{ id, output, isError }]);   // after running tool calls
// where turn = { text, calls: [{ id, name, args }] } and tools are
// { name, description, parameters (JSON Schema) }.

export class ModelError extends Error {
  constructor(status, message, upstream = null, detail = "") {
    super(message);
    this.status = status;
    this.upstream = upstream;
    this.detail = detail;
  }
}

const clip = (s, n) => (s && s.length > n ? s.slice(0, n) + "…" : s ?? "");
const SEARCH_REJECTED = /web_search|server tool|tool type|tools?\b.*(not supported|unsupported|invalid)/i;

const PROVIDERS = {
  openai: "openai",
  anthropic: "anthropic", claude: "anthropic",
  "openai-compatible": "openai-compatible", compatible: "openai-compatible", openrouter: "openai-compatible",
  groq: "openai-compatible", ollama: "openai-compatible", local: "openai-compatible", gemini: "openai-compatible",
};

export function providerName(env) {
  return PROVIDERS[String(env.MODEL_PROVIDER || "openai").trim().toLowerCase()] ?? null;
}

export const DEFAULT_MODELS = { openai: "gpt-6-luna", anthropic: "claude-haiku-5-5" };

export function modelName(env) {
  const p = providerName(env);
  if (p === "openai") return env.MODEL || env.OPENAI_MODEL || DEFAULT_MODELS.openai;
  return env.MODEL || DEFAULT_MODELS[p] || "";
}

// Returns a human-readable reason the model can't run, or null if it's ready.
export function modelConfigError(env) {
  const p = providerName(env);
  if (!p) return `MODEL_PROVIDER "${env.MODEL_PROVIDER}" isn't recognised. Use openai, anthropic or openai-compatible.`;
  if (p === "openai" && !env.OPENAI_API_KEY) return "The gateway needs OPENAI_API_KEY.";
  if (p === "anthropic" && !env.ANTHROPIC_API_KEY) return "The gateway needs ANTHROPIC_API_KEY.";
  if (p === "openai-compatible") {
    if (!env.MODEL_BASE_URL) return "Set MODEL_BASE_URL in wrangler.toml (e.g. https://openrouter.ai/api/v1).";
    if (!env.MODEL) return "Set MODEL in wrangler.toml to the model name your endpoint expects.";
  }
  return null;
}

async function postJson(url, headers, body, label) {
  let response;
  try {
    response = await fetch(url, {
      method: "POST", headers: { "Content-Type": "application/json", ...headers },
      body: JSON.stringify(body), signal: AbortSignal.timeout(90_000),
    });
  } catch {
    throw new ModelError(503, `${label} couldn't be reached.`);
  }
  if (!response.ok) {
    const detail = await response.text().catch(() => "");
    console.log(`${label} error`, response.status, clip(detail, 800));
    const status = response.status === 429 || response.status >= 500 ? 503 : 502;
    const message = response.status === 401 || response.status === 403
      ? `${label} rejected the API key.` : `${label} error ${response.status}.`;
    throw new ModelError(status, message, response.status, detail);
  }
  return response.json();
}

function parseArgs(raw) {
  if (raw && typeof raw === "object") return raw;
  try { return JSON.parse(raw || "{}"); } catch { return null; }
}

// Retries once without web search when a model or account doesn't support it.
function searchFallback(state, send) {
  return async (...args) => {
    try { return await send(...args); } catch (e) {
      if (state.webSearch && e.upstream === 400 && SEARCH_REJECTED.test(e.detail ?? "")) {
        state.webSearch = false;
        return send(...args);
      }
      throw e;
    }
  };
}

// ---------- OpenAI Responses API ----------
function openaiSession(env) {
  const model = modelName(env);
  const state = { webSearch: env.WEB_SEARCH !== "off" };
  let system = "", tools = [], previous = null;
  const send = searchFallback(state, body => postJson("https://api.openai.com/v1/responses",
    { Authorization: "Bearer " + env.OPENAI_API_KEY },
    {
      model, instructions: system, store: true,
      tools: [
        ...tools.map(t => ({ type: "function", name: t.name, description: t.description, parameters: t.parameters })),
        ...(state.webSearch ? [{ type: env.WEB_SEARCH_TOOL || "web_search" }] : []),
      ],
      ...body,
    }, "OpenAI"));
  const turn = resp => {
    previous = resp.id;
    const output = resp.output ?? [];
    return {
      text: output.filter(o => o.type === "message").flatMap(o => o.content ?? [])
        .filter(c => c.type === "output_text" || c.type === "refusal").map(c => c.text ?? c.refusal).join("\n").trim(),
      calls: output.filter(o => o.type === "function_call").map(c => ({ id: c.call_id, name: c.name, args: parseArgs(c.arguments) })),
    };
  };
  return {
    provider: "openai", model, get webSearch() { return state.webSearch; },
    async start(o) {
      system = o.system; tools = o.tools;
      return turn(await send({ input: [...o.history.map(m => ({ role: m.role, content: m.content })), { role: "user", content: o.text }] }));
    },
    async next(results) {
      return turn(await send({
        previous_response_id: previous,
        input: results.map(r => ({ type: "function_call_output", call_id: r.id, output: r.output })),
      }));
    },
  };
}

// ---------- Anthropic Messages API ----------
// Claude needs alternating user/assistant turns starting with the user, so
// history (which can hold extra assistant notes like "(Email sent: …)") is tidied first.
function alternating(history) {
  const out = [];
  for (const m of history) {
    if (!out.length && m.role !== "user") continue;
    const last = out[out.length - 1];
    if (last && last.role === m.role) last.content += "\n" + m.content;
    else out.push({ role: m.role, content: m.content });
  }
  return out;
}

// Models that can hand a refused request to another Claude model server-side.
const FALLBACK_MODELS = /^claude-(fable-5|mythos-5|opus-5|sonnet-5-5)/;

function anthropicSession(env) {
  const model = modelName(env);
  const state = { webSearch: env.WEB_SEARCH !== "off" };
  const fallbacks = FALLBACK_MODELS.test(model);
  let system = "", tools = [], messages = [];
  const send = searchFallback(state, () => postJson("https://api.anthropic.com/v1/messages",
    {
      "x-api-key": env.ANTHROPIC_API_KEY, "anthropic-version": "2023-06-01",
      ...(fallbacks ? { "anthropic-beta": "server-side-fallback-2026-07-01" } : {}),
    },
    {
      model, system, messages, max_tokens: Number(env.MAX_TOKENS) || 4096,
      ...(env.EFFORT ? { output_config: { effort: env.EFFORT } } : {}),
      ...(fallbacks ? { fallbacks: "default" } : {}),
      tools: [
        ...tools.map(t => ({ name: t.name, description: t.description, input_schema: t.parameters })),
        ...(state.webSearch ? [{ type: env.ANTHROPIC_WEB_SEARCH_TOOL || "web_search_20250305", name: "web_search", max_uses: 3 }] : []),
      ],
    }, "Anthropic"));
  const step = async () => {
    let resp = await send();
    messages.push({ role: "assistant", content: resp.content ?? [] });
    // Long web searches can pause the turn; send it back unchanged to continue.
    for (let i = 0; resp.stop_reason === "pause_turn" && i < 3; i++) {
      resp = await send();
      messages.push({ role: "assistant", content: resp.content ?? [] });
    }
    const blocks = resp.content ?? [];
    return {
      text: blocks.filter(b => b.type === "text").map(b => b.text).join("").trim(),
      calls: blocks.filter(b => b.type === "tool_use").map(b => ({ id: b.id, name: b.name, args: parseArgs(b.input) })),
    };
  };
  return {
    provider: "anthropic", model, get webSearch() { return state.webSearch; },
    async start(o) {
      system = o.system; tools = o.tools;
      messages = [...alternating(o.history), { role: "user", content: o.text }];
      if (messages.length > 1 && messages[messages.length - 2].role === "user") {
        const prior = messages.splice(messages.length - 2, 1)[0];
        messages[messages.length - 1].content = prior.content + "\n" + o.text;
      }
      return step();
    },
    async next(results) {
      messages.push({
        role: "user",
        content: results.map(r => ({ type: "tool_result", tool_use_id: r.id, content: r.output, ...(r.isError ? { is_error: true } : {}) })),
      });
      return step();
    },
  };
}

// ---------- OpenAI-compatible /chat/completions ----------
function compatibleSession(env) {
  const model = modelName(env);
  const url = String(env.MODEL_BASE_URL).replace(/\/+$/, "") + "/chat/completions";
  const headers = env.MODEL_API_KEY ? { Authorization: "Bearer " + env.MODEL_API_KEY } : {};
  let tools = [], messages = [];
  const step = async () => {
    const resp = await postJson(url, headers, {
      model, messages,
      tools: tools.map(t => ({ type: "function", function: { name: t.name, description: t.description, parameters: t.parameters } })),
    }, "The model endpoint");
    const msg = resp.choices?.[0]?.message ?? {};
    const toolCalls = msg.tool_calls ?? [];
    messages.push({ role: "assistant", content: msg.content ?? "", ...(toolCalls.length ? { tool_calls: toolCalls } : {}) });
    return {
      text: String(msg.content ?? "").trim(),
      calls: toolCalls.map(c => ({ id: c.id, name: c.function?.name, args: parseArgs(c.function?.arguments) })),
    };
  };
  return {
    provider: "openai-compatible", model, webSearch: false,
    async start(o) {
      tools = o.tools;
      messages = [{ role: "system", content: o.system }, ...o.history.map(m => ({ role: m.role, content: m.content })), { role: "user", content: o.text }];
      return step();
    },
    async next(results) {
      for (const r of results) messages.push({ role: "tool", tool_call_id: r.id, content: r.output });
      return step();
    },
  };
}

export function createModel(env) {
  const problem = modelConfigError(env);
  if (problem) throw new ModelError(503, problem);
  const p = providerName(env);
  if (p === "anthropic") return anthropicSession(env);
  if (p === "openai-compatible") return compatibleSession(env);
  return openaiSession(env);
}
