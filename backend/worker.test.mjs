// Run: node --test backend/worker.test.mjs   (Node 22+, uses built-in node:sqlite as a stand-in for D1)
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import worker from "./worker.mjs";

const TOKEN = "g".repeat(40);
const MAC = "m".repeat(40);

function fakeD1() {
  const db = new DatabaseSync(":memory:");
  db.exec(readFileSync(new URL("./schema.sql", import.meta.url), "utf8"));
  const wrap = (sql, args = []) => ({
    bind: (...a) => wrap(sql, a),
    async all() { return { results: db.prepare(sql).all(...args) }; },
    async first() { return db.prepare(sql).get(...args) ?? null; },
    async run() { const r = db.prepare(sql).run(...args); return { meta: { changes: Number(r.changes) } }; },
  });
  return { prepare: sql => wrap(sql), raw: db };
}

function makeEnv(extra = {}) {
  return {
    DB: fakeD1(), GATEWAY_TOKEN: TOKEN, MAC_TOKEN: MAC, OPENAI_API_KEY: "sk-test",
    JOB_WAIT_MS: "1500", JOB_POLL_MS: "20", USER_NAME: "Alex", ...extra,
  };
}

const req = (path, { method = "GET", body, token = TOKEN, type = "application/json" } = {}) =>
  new Request("https://wa.example" + path, {
    method, headers: { Authorization: "Bearer " + token, "Content-Type": type },
    body: body === undefined ? undefined : typeof body === "string" || body instanceof Uint8Array ? body : JSON.stringify(body),
  });
const call = async (env, path, opts) => {
  const r = await worker.fetch(req(path, opts), env);
  return { status: r.status, body: await r.json() };
};

// Scripted OpenAI: each entry is the `output` array of one /v1/responses call.
function mockFetch(script, { onRequest, google } = {}) {
  const seen = [];
  let i = 0;
  globalThis.fetch = async (url, init = {}) => {
    url = String(url);
    seen.push({ url, init });
    onRequest?.(url, init);
    if (url.includes("/v1/responses")) {
      const step = script[i++];
      if (typeof step === "function") return step(JSON.parse(init.body));
      return Response.json({ id: "resp_" + i, output: step });
    }
    if (url.includes("/v1/audio/transcriptions")) return Response.json({ text: "hello watch" });
    if (url.includes("oauth2.googleapis.com")) return Response.json({ access_token: "ya29", expires_in: 3600 });
    if (url.includes("gmail.googleapis.com")) return google ? google(url, init) : Response.json({});
    throw new Error("unexpected fetch " + url);
  };
  return seen;
}
const say = text => [{ type: "message", content: [{ type: "output_text", text }] }];
const fnCall = (name, args, id = "c1") => [{ type: "function_call", name, call_id: id, arguments: JSON.stringify(args) }];

test("rejects bad tokens and keeps the Mac token separate", async () => {
  const env = makeEnv();
  assert.equal((await call(env, "/notes", { token: "x".repeat(40) })).status, 401);
  assert.equal((await call(env, "/mac/poll", { method: "POST", body: {}, token: TOKEN })).status, 401);
  assert.equal((await call(env, "/notes", { token: MAC })).status, 401);
});

test("notes save idempotently and list newest first", async () => {
  const env = makeEnv();
  await call(env, "/notes", { method: "POST", body: { text: "first", request_id: "note-0001" } });
  await call(env, "/notes", { method: "POST", body: { text: "first", request_id: "note-0001" } });
  await call(env, "/notes", { method: "POST", body: { text: "buy oat milk", request_id: "note-0002" } });
  const { body } = await call(env, "/notes");
  assert.equal(body.notes.length, 2);
  const search = await call(env, "/notes?q=oat");
  assert.equal(search.body.notes.length, 1);
});

test("audio is forwarded for transcription", async () => {
  const env = makeEnv();
  const seen = mockFetch([]);
  const r = await call(env, "/audio", { method: "POST", body: new Uint8Array([1, 2, 3]), type: "audio/mp4" });
  assert.equal(r.status, 200);
  assert.equal(r.body.transcript, "hello watch");
  assert.ok(seen[0].url.includes("transcriptions"));
});

test("ask answers, stores history and memory, and is idempotent", async () => {
  const env = makeEnv();
  let secondBody;
  mockFetch([
    fnCall("remember", { fact: "Prefers oat milk" }),
    body => { secondBody = body; return Response.json({ id: "r2", output: say("Noted.") }); },
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "I only drink oat milk", request_id: "ask-00001" } });
  assert.equal(r.body.message, "Noted.");
  assert.equal(secondBody.previous_response_id, "resp_1");
  assert.equal(secondBody.input[0].type, "function_call_output");
  const mem = await call(env, "/memory");
  assert.deepEqual(mem.body.facts.map(f => f.fact), ["Prefers oat milk"]);

  // Same request id: no new OpenAI call, same answer.
  mockFetch([]);
  const again = await call(env, "/ask", { method: "POST", body: { text: "I only drink oat milk", request_id: "ask-00001" } });
  assert.equal(again.body.message, "Noted.");

  // Next request carries history and memory.
  let third;
  mockFetch([body => { third = body; return Response.json({ id: "r3", output: say("Oat.") }); }]);
  await call(env, "/ask", { method: "POST", body: { text: "what milk do I like", request_id: "ask-00002" } });
  assert.match(third.instructions, /Prefers oat milk/);
  assert.equal(third.input.length, 3);
  assert.equal(third.input[0].content, "I only drink oat milk");
});

test("email needs confirmation, then sends through Gmail", async () => {
  const env = makeEnv({ GOOGLE_CLIENT_ID: "id", GOOGLE_CLIENT_SECRET: "s", GOOGLE_REFRESH_TOKEN: "rt" });
  mockFetch([fnCall("gmail_send", { to: "sam@example.com", subject: "Lunch", body: "Friday works. Alex" }), say("Email to Sam is ready, tap Confirm.")]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "email sam friday works", request_id: "ask-00003" } });
  assert.equal(r.body.status, "needs_confirmation");
  assert.match(r.body.action.summary, /sam@example.com/);

  let sentRaw;
  mockFetch([], { google: (url, init) => { sentRaw = JSON.parse(init.body).raw; return Response.json({ id: "m1" }); } });
  const c = await call(env, `/actions/${r.body.action.id}/confirm`, { method: "POST", body: {} });
  assert.equal(c.body.message, "Email sent.");
  const decoded = Buffer.from(sentRaw, "base64url").toString();
  assert.match(decoded, /To: sam@example.com/);
  assert.match(decoded, /Subject: Lunch/);
  const twice = await call(env, `/actions/${r.body.action.id}/confirm`, { method: "POST", body: {} });
  assert.equal(twice.body.status, "done");
});

test("cancel leaves email unsent", async () => {
  const env = makeEnv();
  mockFetch([fnCall("gmail_send", { to: "a@b.co", body: "hi" }), say("Ready.")]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "email", request_id: "ask-00004" } });
  const seen = mockFetch([]);
  const c = await call(env, `/actions/${r.body.action.id}/cancel`, { method: "POST", body: {} });
  assert.equal(c.body.status, "cancelled");
  assert.equal(seen.length, 0);
});

test("calendar tool round-trips through the Mac queue", async () => {
  const env = makeEnv();
  await call(env, "/mac/poll", { method: "POST", body: { projects: ["blog"] }, token: MAC }); // Mac online
  let finalInput;
  mockFetch([
    fnCall("calendar_events", { days_ahead: 0 }),
    body => { finalInput = body.input; return Response.json({ id: "r", output: say("Dentist at 3.") }); },
  ]);
  // Simulate the Mac agent answering while the gateway waits.
  const mac = (async () => {
    for (let i = 0; i < 50; i++) {
      await new Promise(r => setTimeout(r, 20));
      const p = await call(env, "/mac/poll", { method: "POST", body: {}, token: MAC });
      if (p.body.job) {
        assert.equal(p.body.job.kind, "calendar_events");
        await call(env, `/mac/jobs/${p.body.job.id}`, { method: "POST", body: { status: "done", result: { events: [{ title: "Dentist" }] } }, token: MAC });
        return;
      }
    }
  })();
  const r = await call(env, "/ask", { method: "POST", body: { text: "what's on today", request_id: "ask-00005" } });
  await mac;
  assert.equal(r.body.message, "Dentist at 3.");
  assert.match(finalInput[0].output, /Dentist/);
});

test("calendar read fails fast when the Mac is offline; reminders queue", async () => {
  const env = makeEnv();
  let out1;
  mockFetch([fnCall("calendar_events", {}), b => { out1 = b.input[0].output; return Response.json({ id: "x", output: say("Mac is asleep.") }); }]);
  await call(env, "/ask", { method: "POST", body: { text: "calendar", request_id: "ask-00006" } });
  assert.match(out1, /asleep or offline/);

  let out2;
  mockFetch([fnCall("reminder_add", { title: "Call mum" }), b => { out2 = b.input[0].output; return Response.json({ id: "y", output: say("Queued.") }); }]);
  await call(env, "/ask", { method: "POST", body: { text: "remind me", request_id: "ask-00007" } });
  assert.match(out2, /queued/);
  const p = await call(env, "/mac/poll", { method: "POST", body: {}, token: MAC });
  assert.equal(p.body.job.kind, "reminder_add");
});

test("code tasks need confirmation before the Mac sees them; project names reach the model", async () => {
  const env = makeEnv();
  await call(env, "/mac/poll", { method: "POST", body: { projects: ["blog", "wrist-agent"] }, token: MAC });
  let tools;
  mockFetch([
    b => { tools = b.tools; return Response.json({ id: "a", output: fnCall("run_code_task", { project: "blog", instruction: "Add a README" }) }); },
    say("Ready for Claude Code, tap Confirm."),
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "in blog add a readme", request_id: "ask-00008" } });
  assert.match(tools.find(t => t.name === "run_code_task").description, /blog, wrist-agent/);
  assert.equal((await call(env, "/mac/poll", { method: "POST", body: {}, token: MAC })).body.job, null);
  await call(env, `/actions/${r.body.action.id}/confirm`, { method: "POST", body: {} });
  const p = await call(env, "/mac/poll", { method: "POST", body: {}, token: MAC });
  assert.equal(p.body.job.kind, "code");
  assert.equal(p.body.job.payload.instruction, "Add a README");
  // Claimed once only.
  assert.equal((await call(env, "/mac/poll", { method: "POST", body: {}, token: MAC })).body.job, null);
  await call(env, `/mac/jobs/${p.body.job.id}`, { method: "POST", body: { status: "done", result: "Added README.md" }, token: MAC });
  const jobs = await call(env, "/jobs");
  assert.equal(jobs.body.jobs[0].status, "done");
  assert.equal(jobs.body.jobs[0].result, "Added README.md");
});

test("memory import strips bullets and skips duplicates", async () => {
  const env = makeEnv();
  const r = await call(env, "/memory", { method: "POST", body: { text: "- Lives in London\n* Works in data science\n1. Lives in London\n\nok" } });
  assert.equal(r.body.added, 2);
});

test("falls back without web search if the model rejects it", async () => {
  const env = makeEnv();
  let attempt = 0;
  mockFetch([
    () => { attempt++; return new Response('{"error":{"message":"Tool web_search is not supported"}}', { status: 400 }); },
    b => { assert.ok(b.tools.every(t => t.type === "function")); return Response.json({ id: "z", output: say("Hi.") }); },
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "hi", request_id: "ask-00009" } });
  assert.equal(r.body.message, "Hi.");
  assert.equal(attempt, 1);
});

// ---------- model providers ----------
import { resetMcpState } from "./mcp.mjs";

// Routes fetches by URL to handlers; returns the list of requests seen.
function route(handlers) {
  const seen = [];
  globalThis.fetch = async (url, init = {}) => {
    url = String(url);
    const body = init.body && typeof init.body === "string" ? JSON.parse(init.body) : null;
    seen.push({ url, init, body });
    for (const [match, fn] of handlers) if (url.includes(match)) return fn(body, init, url);
    throw new Error("unexpected fetch " + url);
  };
  return seen;
}
const queue = steps => { let i = 0; return (b, init) => { const s = steps[i++]; return typeof s === "function" ? s(b, init) : Response.json(s); }; };

test("anthropic: tool loop, tool_result shape, alternating history and web search tool", async () => {
  const env = makeEnv({ MODEL_PROVIDER: "anthropic", ANTHROPIC_API_KEY: "sk-ant", OPENAI_API_KEY: undefined });
  env.DB.raw.exec("INSERT INTO wa_messages (role, content) VALUES ('assistant', '(Email sent)'), ('user', 'hi'), ('assistant', 'hello'), ('assistant', '(Cancelled)')");
  const bodies = [];
  const seen = route([["api.anthropic.com", queue([
    b => { bodies.push(structuredClone(b)); return Response.json({ stop_reason: "tool_use", content: [{ type: "text", text: "Saving." }, { type: "tool_use", id: "tu1", name: "remember", input: { fact: "Likes jazz" } }] }); },
    b => { bodies.push(structuredClone(b)); return Response.json({ stop_reason: "end_turn", content: [{ type: "text", text: "Noted" }, { type: "text", text: ", jazz." }] }); },
  ])]]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "I like jazz", request_id: "ant-00001" } });
  assert.equal(r.status, 200);
  assert.equal(r.body.message, "Noted, jazz.");
  assert.equal(seen[0].init.headers["x-api-key"], "sk-ant");
  assert.equal(bodies[0].model, "claude-haiku-5-5");
  assert.deepEqual(bodies[0].messages.map(m => m.role), ["user", "assistant", "user"]);
  assert.equal(bodies[0].messages[1].content, "hello\n(Cancelled)");
  assert.ok(bodies[0].tools.some(t => t.name === "remember" && t.input_schema.type === "object"));
  assert.ok(bodies[0].tools.some(t => t.name === "web_search" && t.type.startsWith("web_search_")));
  const last = bodies[1].messages.at(-1);
  assert.equal(last.role, "user");
  assert.equal(last.content[0].type, "tool_result");
  assert.equal(last.content[0].tool_use_id, "tu1");
  assert.equal(bodies[1].messages.at(-2).content[1].type, "tool_use");
  assert.deepEqual((await call(env, "/memory")).body.facts.map(f => f.fact), ["Likes jazz"]);
});

test("anthropic: continues pause_turn and drops web search if rejected", async () => {
  const env = makeEnv({ MODEL_PROVIDER: "anthropic", ANTHROPIC_API_KEY: "k" });
  const bodies = [];
  route([["api.anthropic.com", queue([
    () => new Response('{"error":{"message":"web_search tool is not supported for this model"}}', { status: 400 }),
    b => { bodies.push(structuredClone(b)); return Response.json({ stop_reason: "pause_turn", content: [{ type: "text", text: "Looking" }] }); },
    b => { bodies.push(structuredClone(b)); return Response.json({ stop_reason: "end_turn", content: [{ type: "text", text: "Found it." }] }); },
  ])]]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "search", request_id: "ant-00002" } });
  assert.equal(r.body.message, "Found it.");
  assert.ok(bodies[0].tools.every(t => !t.type));
  assert.equal(bodies[1].messages.at(-1).role, "assistant");
});

test("openai-compatible: chat completions tool loop without web search", async () => {
  const env = makeEnv({ MODEL_PROVIDER: "openai-compatible", MODEL_BASE_URL: "https://openrouter.ai/api/v1/", MODEL: "meta/llama", MODEL_API_KEY: "or-key" });
  const bodies = [];
  const seen = route([["openrouter.ai/api/v1/chat/completions", queue([
    b => { bodies.push(structuredClone(b)); return Response.json({ choices: [{ message: { role: "assistant", content: null, tool_calls: [{ id: "t1", type: "function", function: { name: "save_note", arguments: '{"text":"milk"}' } }] } }] }); },
    b => { bodies.push(structuredClone(b)); return Response.json({ choices: [{ message: { role: "assistant", content: "Saved." } }] }); },
  ])]]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "note milk", request_id: "cmp-00001" } });
  assert.equal(r.body.message, "Saved.");
  assert.equal(seen[0].init.headers.Authorization, "Bearer or-key");
  assert.equal(bodies[0].model, "meta/llama");
  assert.equal(bodies[0].messages[0].role, "system");
  assert.match(bodies[0].messages[0].content, /no web search/);
  assert.equal(bodies[0].tools[0].type, "function");
  assert.equal(bodies[1].messages.at(-1).role, "tool");
  assert.equal(bodies[1].messages.at(-1).tool_call_id, "t1");
  assert.equal((await call(env, "/notes")).body.notes[0].text, "milk");
});

test("misconfigured provider gives a clear error and health says so", async () => {
  const env = makeEnv({ MODEL_PROVIDER: "anthropic" });
  const r = await call(env, "/ask", { method: "POST", body: { text: "hi", request_id: "cfg-00001" } });
  assert.equal(r.status, 503);
  assert.match(r.body.message, /ANTHROPIC_API_KEY/);
  const h = await worker.fetch(new Request("https://wa.example/health"), env);
  const hb = await h.json();
  assert.equal(hb.status, "setup_required");
  assert.match(hb.model.problem, /ANTHROPIC_API_KEY/);
  const bad = await call(makeEnv({ MODEL_PROVIDER: "skynet" }), "/ask", { method: "POST", body: { text: "hi" } });
  assert.match(bad.body.message, /isn't recognised/);
});

test("transcription can use another OpenAI-compatible endpoint", async () => {
  const env = makeEnv({ OPENAI_API_KEY: undefined, TRANSCRIPTION_BASE_URL: "https://api.groq.com/openai/v1", TRANSCRIPTION_API_KEY: "gsk" });
  const seen = route([["api.groq.com/openai/v1/audio/transcriptions", () => Response.json({ text: "hi from groq" })]]);
  const r = await call(env, "/audio", { method: "POST", body: new Uint8Array([1]), type: "audio/mp4" });
  assert.equal(r.body.transcript, "hi from groq");
  assert.equal(seen[0].init.headers.Authorization, "Bearer gsk");
});

// ---------- MCP ----------
// A tiny fake MCP server. sse: answer with text/event-stream. Tracks calls.
function fakeMcp({ sse = false, tools, onCall, expireAfterInit = false } = {}) {
  const log = [];
  let sessions = 0;
  let expired = false;
  const reply = (msg, extra = {}) => sse
    ? new Response(`event: message\ndata: ${JSON.stringify(msg)}\n\n`, { headers: { "Content-Type": "text/event-stream", ...extra } })
    : Response.json(msg, { headers: extra });
  const handler = (body, init) => {
    log.push({ method: body.method, session: init.headers["Mcp-Session-Id"], auth: init.headers.Authorization, version: init.headers["MCP-Protocol-Version"] });
    if (body.method === "initialize") {
      sessions++;
      return reply({ jsonrpc: "2.0", id: body.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "fake" } } }, { "Mcp-Session-Id": "s" + sessions });
    }
    if (body.method === "notifications/initialized") return new Response(null, { status: 202 });
    if (expireAfterInit && !expired && body.method === "tools/call") { expired = true; return new Response("gone", { status: 404 }); }
    if (body.method === "tools/list") return reply({ jsonrpc: "2.0", id: body.id, result: { tools } });
    if (body.method === "tools/call") return reply({ jsonrpc: "2.0", id: body.id, result: onCall(body.params) });
    return reply({ jsonrpc: "2.0", id: body.id, error: { code: -32601, message: "nope" } });
  };
  return { handler, log, sessions: () => sessions };
}

const NOTION_TOOLS = [
  { name: "search", description: "Search pages", inputSchema: { type: "object", properties: { query: { type: "string" } } }, annotations: { readOnlyHint: true } },
  { name: "create-page", description: "Create a page", inputSchema: { type: "object", properties: { title: { type: "string" } } } },
  { name: "secret_admin", description: "hidden", inputSchema: {} },
];

test("mcp: read-only tools run straight away, over SSE, with token and session headers", async () => {
  resetMcpState();
  const server = fakeMcp({ sse: true, tools: NOTION_TOOLS, onCall: p => ({ content: [{ type: "text", text: `Found "${p.arguments.query}" in Roadmap` }] }) });
  const env = makeEnv({ MCP_SERVERS: JSON.stringify([{ name: "notion", url: "https://mcp.notion.test/mcp", token: "ntn", tools: ["search", "create-page"] }]) });
  let firstBody, secondBody;
  route([
    ["mcp.notion.test", server.handler],
    ["/v1/responses", queue([
      b => { firstBody = b; return Response.json({ id: "r1", output: fnCall("notion__search", { query: "launch" }) }); },
      b => { secondBody = b; return Response.json({ id: "r2", output: say("It's in Roadmap.") }); },
    ])],
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "find launch in notion", request_id: "mcp-00001" } });
  assert.equal(r.body.status, "answered");
  assert.equal(r.body.message, "It's in Roadmap.");
  const names = firstBody.tools.map(t => t.name);
  assert.ok(names.includes("notion__search") && names.includes("notion__create-page"));
  assert.ok(!names.includes("notion__secret_admin"));
  assert.match(firstBody.instructions, /Connected services.*notion/);
  assert.match(secondBody.input[0].output, /Roadmap/);
  const call1 = server.log.find(l => l.method === "tools/call");
  assert.equal(call1.auth, "Bearer ntn");
  assert.equal(call1.session, "s1");
  assert.equal(call1.version, "2025-06-18");
});

test("mcp: write tools wait for Confirm, then run on the gateway (never the Mac)", async () => {
  resetMcpState();
  const calls = [];
  const server = fakeMcp({ tools: NOTION_TOOLS, onCall: p => { calls.push(p); return { content: [{ type: "text", text: "Created page Ideas" }] }; } });
  const env = makeEnv({ MCP_SERVERS: JSON.stringify([{ name: "notion", url: "https://mcp.notion.test/mcp" }]) });
  route([
    ["mcp.notion.test", server.handler],
    ["/v1/responses", queue([{ id: "a", output: fnCall("notion__create-page", { title: "Ideas" }) }, { id: "b", output: say("Ready, tap Confirm.") }])],
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "make a page called ideas", request_id: "mcp-00002" } });
  assert.equal(r.body.status, "needs_confirmation");
  assert.match(r.body.action.summary, /notion: create-page/);
  assert.equal(calls.length, 0);
  assert.equal((await call(env, "/mac/poll", { method: "POST", body: {}, token: MAC })).body.job, null);
  const c = await call(env, `/actions/${r.body.action.id}/confirm`, { method: "POST", body: {} });
  assert.equal(c.body.status, "done");
  assert.equal(c.body.message, "Created page Ideas");
  assert.deepEqual(calls[0], { name: "create-page", arguments: { title: "Ideas" } });
  const again = await call(env, `/actions/${r.body.action.id}/confirm`, { method: "POST", body: {} });
  assert.equal(again.body.status, "done");
  assert.equal(calls.length, 1);
});

test("mcp: confirm=none and auto_approve skip the tap; expired sessions reconnect", async () => {
  resetMcpState();
  const server = fakeMcp({ tools: NOTION_TOOLS, expireAfterInit: true, onCall: () => ({ content: [{ type: "text", text: "ok" }] }) });
  const env = makeEnv({ MCP_SERVERS: JSON.stringify({ home: { url: "https://ha.test/mcp", confirm: "none" } }) });
  route([
    ["ha.test", server.handler],
    ["/v1/responses", queue([{ id: "a", output: fnCall("home__create-page", { title: "x" }) }, { id: "b", output: say("Done.") }])],
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "do it", request_id: "mcp-00003" } });
  assert.equal(r.body.status, "answered");
  assert.equal(server.sessions(), 2);

  resetMcpState();
  const auto = fakeMcp({ tools: NOTION_TOOLS, onCall: () => ({ content: [{ type: "text", text: "made" }] }) });
  const env2 = makeEnv({ MCP_SERVERS: JSON.stringify([{ name: "n", url: "https://n.test/mcp", auto_approve: ["create-page"] }]) });
  route([["n.test", auto.handler], ["/v1/responses", queue([{ id: "a", output: fnCall("n__create-page", {}) }, { id: "b", output: say("Made.") }])]]);
  assert.equal((await call(env2, "/ask", { method: "POST", body: { text: "x", request_id: "mcp-00004" } })).body.status, "answered");
});

test("mcp: a broken server doesn't break the agent, and /mcp reports it", async () => {
  resetMcpState();
  const env = makeEnv({ MCP_SERVERS: JSON.stringify([{ name: "down", url: "https://down.test/mcp" }, { name: "bad", url: "http://insecure.test" }]) });
  let body;
  route([
    ["down.test", () => new Response("nope", { status: 401 })],
    ["/v1/responses", b => { body = b; return Response.json({ id: "a", output: say("Hi.") }); }],
  ]);
  const r = await call(env, "/ask", { method: "POST", body: { text: "hi", request_id: "mcp-00005" } });
  assert.equal(r.body.message, "Hi.");
  assert.match(body.instructions, /down rejected the token/);
  const m = await call(env, "/mcp");
  assert.deepEqual(m.body.servers, ["down"]);
  assert.ok(m.body.errors.some(e => /bad/.test(e)));
  const h = await (await worker.fetch(new Request("https://wa.example/health"), env)).json();
  assert.equal(h.mcp_servers, 1);
});

test("mcp: tool errors come back to the model as errors", async () => {
  resetMcpState();
  const server = fakeMcp({ tools: NOTION_TOOLS, onCall: () => ({ isError: true, content: [{ type: "text", text: "Page not found" }] }) });
  const env = makeEnv({ MCP_SERVERS: JSON.stringify([{ name: "notion", url: "https://mcp.notion.test/mcp" }]) });
  let out;
  route([["mcp.notion.test", server.handler], ["/v1/responses", queue([{ id: "a", output: fnCall("notion__search", { query: "x" }) }, b => { out = b.input[0].output; return Response.json({ id: "b", output: say("Not found.") }); }])]]);
  await call(env, "/ask", { method: "POST", body: { text: "x", request_id: "mcp-00006" } });
  assert.deepEqual(JSON.parse(out), { error: "Page not found" });
});
