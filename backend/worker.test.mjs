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
