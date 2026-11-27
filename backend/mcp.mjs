// Remote MCP servers as agent tools (Streamable HTTP transport).
//
// Configure with the MCP_SERVERS secret, a JSON array:
//   [{ "name": "notion", "url": "https://mcp.example.com/mcp", "token": "…" },
//    { "name": "home", "url": "https://ha.example.com/mcp_server/sse", "token": "…",
//      "tools": ["HassTurnOn", "HassTurnOff"], "confirm": "none" }]
//
// Per-server options:
//   name          short id, becomes the tool prefix (notion__search)          required
//   url           the server's MCP endpoint (https)                           required
//   token         sent as "Authorization: Bearer <token>"                     optional
//   headers       extra HTTP headers, e.g. {"X-API-Key": "…"}                 optional
//   tools         only expose these tool names                                optional
//   confirm       "writes" (default): tools not marked read-only wait for a
//                 Confirm tap on the watch. "all": every tool waits.
//                 "none": nothing waits (only for servers you fully trust).
//   auto_approve  tool names that never wait, e.g. ["search"]                 optional
//   timeout_ms    per-request timeout, default 15000                         optional

const PROTOCOL_VERSION = "2025-06-18";
const LIST_TTL_MS = 5 * 60_000;
const MAX_RESULT_CHARS = 6000;

export class McpError extends Error {}
class SessionExpired extends Error {}

const clip = (s, n) => (s && s.length > n ? s.slice(0, n) + "…" : s ?? "");
const state = new Map(); // server name -> { session, protocol, tools, listedAt }
let rpcId = 0;

// ---------- config ----------
export function mcpConfig(env) {
  if (!env.MCP_SERVERS) return { servers: [], error: null };
  let raw;
  try { raw = JSON.parse(env.MCP_SERVERS); } catch { return { servers: [], error: "MCP_SERVERS isn't valid JSON." }; }
  if (raw && !Array.isArray(raw) && typeof raw === "object") raw = Object.entries(raw).map(([name, v]) => ({ name, ...v }));
  if (!Array.isArray(raw)) return { servers: [], error: "MCP_SERVERS should be a JSON array of servers." };
  const servers = [];
  const problems = [];
  for (const s of raw) {
    const name = String(s?.name ?? "").toLowerCase().replace(/[^a-z0-9_-]/g, "").slice(0, 20);
    let url = null;
    try { url = new URL(s?.url); } catch {}
    if (!name || !url || url.protocol !== "https:") { problems.push(`skipped "${s?.name ?? "?"}": needs a name and an https url`); continue; }
    if (servers.some(x => x.name === name)) { problems.push(`skipped duplicate server name "${name}"`); continue; }
    servers.push({
      name, url: url.toString(),
      token: s.token ? String(s.token) : null,
      headers: s.headers && typeof s.headers === "object" ? Object.fromEntries(Object.entries(s.headers).map(([k, v]) => [k, String(v)])) : {},
      tools: Array.isArray(s.tools) ? new Set(s.tools.map(String)) : null,
      confirm: ["all", "none"].includes(s.confirm) ? s.confirm : "writes",
      autoApprove: new Set(Array.isArray(s.auto_approve) ? s.auto_approve.map(String) : []),
      timeout: Math.min(Math.max(Number(s.timeout_ms) || 15_000, 1000), 60_000),
    });
  }
  return { servers, error: problems.length ? problems.join("; ") : null };
}

// ---------- JSON-RPC over Streamable HTTP ----------
async function readSse(response, id) {
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  try {
    for (;;) {
      const { value, done } = await reader.read();
      buffer += decoder.decode(value ?? new Uint8Array(), { stream: !done });
      let cut;
      while ((cut = buffer.search(/\r?\n\r?\n/)) !== -1) {
        const event = buffer.slice(0, cut);
        buffer = buffer.slice(cut).replace(/^\r?\n\r?\n/, "");
        const data = event.split(/\r?\n/).filter(l => l.startsWith("data:")).map(l => l.slice(5).replace(/^ /, "")).join("\n");
        if (!data) continue;
        let msg;
        try { msg = JSON.parse(data); } catch { continue; }
        const found = [].concat(msg).find(m => m && m.id === id);
        if (found) return found;
      }
      if (done) break;
    }
  } finally {
    reader.cancel().catch(() => {});
  }
  throw new McpError("the server closed the stream without answering");
}

async function rpc(server, method, params, { notification = false } = {}) {
  const s = state.get(server.name) ?? {};
  const headers = {
    "Content-Type": "application/json", Accept: "application/json, text/event-stream",
    ...server.headers,
    ...(server.token ? { Authorization: "Bearer " + server.token } : {}),
    ...(s.session ? { "Mcp-Session-Id": s.session } : {}),
    ...(s.protocol ? { "MCP-Protocol-Version": s.protocol } : {}),
  };
  const id = notification ? undefined : ++rpcId;
  const body = notification ? { jsonrpc: "2.0", method } : { jsonrpc: "2.0", id, method, params: params ?? {} };
  let response;
  try {
    response = await fetch(server.url, { method: "POST", headers, body: JSON.stringify(body), signal: AbortSignal.timeout(server.timeout) });
  } catch (e) {
    throw new McpError(e?.name === "TimeoutError" ? "timed out" : "couldn't be reached");
  }
  if (response.status === 404 && s.session) throw new SessionExpired();
  if (!response.ok) {
    const detail = await response.text().catch(() => "");
    console.log("mcp error", server.name, method, response.status, clip(detail, 300));
    throw new McpError(response.status === 401 || response.status === 403 ? "rejected the token" : `returned HTTP ${response.status}`);
  }
  if (notification) return { result: null, session: null };
  const type = response.headers.get("Content-Type") ?? "";
  let msg;
  if (type.includes("text/event-stream")) msg = await readSse(response, id);
  else {
    const data = await response.json().catch(() => null);
    msg = [].concat(data).find(m => m && m.id === id);
  }
  if (!msg) throw new McpError("sent a reply that isn't valid MCP");
  if (msg.error) throw new McpError(clip(String(msg.error.message ?? "error"), 200));
  return { result: msg.result, session: response.headers.get("Mcp-Session-Id") };
}

async function connect(server) {
  state.set(server.name, {});
  const { result, session } = await rpc(server, "initialize", {
    protocolVersion: PROTOCOL_VERSION, capabilities: {},
    clientInfo: { name: "wrist-agent", version: "1.1.0" },
  });
  state.set(server.name, { session, protocol: result?.protocolVersion || PROTOCOL_VERSION });
  await rpc(server, "notifications/initialized", null, { notification: true });
}

// Runs an MCP request, reconnecting once if there's no session or it expired.
async function request(server, method, params) {
  if (!state.get(server.name)?.protocol) await connect(server);
  try { return (await rpc(server, method, params)).result; } catch (e) {
    if (!(e instanceof SessionExpired)) throw e;
    await connect(server);
    return (await rpc(server, method, params)).result;
  }
}

// ---------- tools ----------
async function serverTools(server) {
  const s = state.get(server.name);
  if (s?.tools && Date.now() - s.listedAt < LIST_TTL_MS) return s.tools;
  const tools = [];
  let cursor;
  for (let page = 0; page < 5; page++) {
    const result = await request(server, "tools/list", cursor ? { cursor } : {});
    tools.push(...(result?.tools ?? []));
    cursor = result?.nextCursor;
    if (!cursor) break;
  }
  const visible = tools.filter(t => t?.name && (!server.tools || server.tools.has(t.name)));
  Object.assign(state.get(server.name), { tools: visible, listedAt: Date.now() });
  return visible;
}

const toolKey = (server, tool) => `${server}__${tool}`.replace(/[^A-Za-z0-9_-]/g, "_").slice(0, 64);

function schema(input) {
  const s = input && typeof input === "object" ? { ...input } : {};
  s.type = "object";
  if (!s.properties || typeof s.properties !== "object") s.properties = {};
  return s;
}

function needsConfirmation(server, tool) {
  if (server.autoApprove.has(tool.name)) return false;
  if (server.confirm === "none") return false;
  if (server.confirm === "all") return true;
  return tool.annotations?.readOnlyHint !== true;
}

// Lists tools from every configured server. A broken server never breaks
// the agent: its error is returned so the model can tell the user.
export async function loadMcpTools(env) {
  const { servers, error } = mcpConfig(env);
  const errors = error ? [error] : [];
  const max = Math.max(Number(env.MCP_MAX_TOOLS) || 40, 1);
  const lists = await Promise.allSettled(servers.map(serverTools));
  const tools = [];
  servers.forEach((server, i) => {
    const r = lists[i];
    if (r.status === "rejected") { errors.push(`${server.name} ${r.reason?.message ?? "failed"}`); return; }
    for (const t of r.value) {
      if (tools.length >= max) { errors.push(`tool limit (${max}) reached; set MCP_MAX_TOOLS or a "tools" list`); return; }
      let name = toolKey(server.name, t.name);
      for (let n = 2; tools.some(x => x.name === name); n++) name = toolKey(server.name, t.name).slice(0, 60) + "_" + n;
      tools.push({
        name,
        description: clip(`[${server.name}] ${t.description ?? t.title ?? t.name}`, 1000),
        parameters: schema(t.inputSchema),
        mcp: { server: server.name, tool: t.name, confirm: needsConfirmation(server, t) },
      });
    }
  });
  return { tools, errors: [...new Set(errors)], servers: servers.map(s => s.name) };
}

function resultText(result) {
  const parts = (result?.content ?? []).map(c => {
    if (c.type === "text") return c.text;
    if (c.type === "resource") return c.resource?.text ?? `[resource ${c.resource?.uri ?? ""}]`;
    if (c.type === "resource_link") return `[link ${c.name ?? ""} ${c.uri ?? ""}]`.trim();
    return `[${c.type}]`;
  });
  let text = parts.join("\n").trim();
  if (!text && result?.structuredContent !== undefined) text = JSON.stringify(result.structuredContent);
  return clip(text, MAX_RESULT_CHARS);
}

export async function callMcpTool(env, serverName, tool, args) {
  const server = mcpConfig(env).servers.find(s => s.name === serverName);
  if (!server) throw new McpError(`the MCP server "${serverName}" is no longer configured`);
  const result = await request(server, "tools/call", { name: tool, arguments: args ?? {} });
  return { text: resultText(result), isError: result?.isError === true };
}

// For tests: forget sessions and cached tool lists.
export function resetMcpState() { state.clear(); }
