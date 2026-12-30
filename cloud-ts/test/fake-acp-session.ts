// A fake ACP harness with a durable session, for the move and host-call tests. Like Claude
// Code it keeps each session's transcript at <home>/.claude/projects/<cwd as dashes>/<id>.jsonl,
// supports session/load (replaying the history), and uses the MCP servers it is configured with.
//
// Prompts it understands:
//   write <file> <text>        writes a file in the session's folder
//   commit <message>           git add -A && git commit
//   hostcall <operation> <json params>   calls the cmux-host MCP tool and answers with its text
//   env <NAME>                 answers "<NAME>=<value in the harness's environment>"
//   model                      one model call with the harness's own route, as Claude Code makes it; a 401 fails the
//                              turn with "Authentication required", as the Claude harness does
//   hostops                    answers with the host_operations tool's text
// With CLOUD_TS_FAKE_HANG_LOAD set, session/load prints one update and never answers.
//   anything else              answers "turn <n>: <prompt>", n counting this session's user turns
import { spawn, spawnSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

type Mcp = { name: string; command: string; args: string[]; env: { name: string; value: string }[] };
const home = process.env.CLOUD_TS_HARNESS_HOME ?? process.env.CLOUD_TS_HOME ?? process.env.HOME ?? "/tmp";
const out = (o: unknown) => process.stdout.write(`${JSON.stringify(o)}\n`);
const sessions = new Map<string, { cwd: string; mcp: Mcp[] }>();
const file = (cwd: string, sid: string) => join(home, ".claude", "projects", cwd.replace(/[^a-zA-Z0-9]/g, "-"), `${sid}.jsonl`);
const lines = (p: string) =>
  readFileSync(p, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((l) => JSON.parse(l) as { role: "user" | "assistant"; text: string });

/** One MCP tools/call against a configured stdio server; resolves with the tool's text. */
function mcpCall(m: Mcp, tool: string, args: unknown): Promise<string> {
  return new Promise((resolve) => {
    const p = spawn(m.command, m.args, { env: { ...process.env, ...Object.fromEntries(m.env.map((e) => [e.name, e.value])) }, stdio: ["pipe", "pipe", "inherit"] });
    let buf = "";
    p.stdout.on("data", (d) => {
      buf += d;
      let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const msg = JSON.parse(buf.slice(0, nl));
        buf = buf.slice(nl + 1);
        if (msg.id === 1) p.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: tool, arguments: args } })}\n`);
        if (msg.id === 2) {
          resolve(`${msg.result?.isError ? "error: " : ""}${msg.result?.content?.[0]?.text ?? JSON.stringify(msg.error)}`);
          p.stdin.end();
        }
      }
    });
    p.on("error", (e) => resolve(`error: ${e.message}`));
    p.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {} } })}\n`);
  });
}

async function answer(sid: string, text: string): Promise<string> {
  const s = sessions.get(sid)!;
  const p = file(s.cwd, sid);
  appendFileSync(p, `${JSON.stringify({ role: "user", text })}\n`);
  const [verb, a, ...rest] = text.split(" ");
  const host = s.mcp.find((m) => m.name === "cmux-host");
  let reply: string;
  if (verb === "write" && a) {
    mkdirSync(dirname(join(s.cwd, a)), { recursive: true });
    writeFileSync(join(s.cwd, a), `${rest.join(" ")}\n`);
    reply = `wrote ${a}`;
  } else if (verb === "commit") {
    spawnSync("git", ["add", "-A"], { cwd: s.cwd });
    const r = spawnSync("git", ["-c", "user.name=agent", "-c", "user.email=agent@example.invalid", "commit", "-q", "-m", [a, ...rest].join(" ")], { cwd: s.cwd });
    reply = r.status === 0 ? "committed" : `commit failed: ${r.stderr}`;
  } else if (verb === "hostcall" && a) reply = host ? await mcpCall(host, "host_call", { operation: a, params: JSON.parse(rest.join(" ") || "{}") }) : "error: no cmux-host MCP server";
  else if (verb === "env" && a) reply = `${a}=${process.env[a] ?? ""}`;
  else if (verb === "hostops") reply = host ? await mcpCall(host, "host_operations", {}) : "error: no cmux-host MCP server";
  else if (verb === "model") {
    const [k, v] = (process.env.ANTHROPIC_CUSTOM_HEADERS ?? "").split(": ");
    const r = await fetch(`${process.env.ANTHROPIC_BASE_URL}/v1/messages`, {
      method: "POST",
      headers: { authorization: `Bearer ${process.env.ANTHROPIC_AUTH_TOKEN}`, "content-type": "application/json", ...(k && v ? { [k]: v } : {}) },
      body: JSON.stringify({ model: "claude-opus-5-5", max_tokens: 5, messages: [{ role: "user", content: "hi" }] }),
    });
    const said = (await r.json()) as { content?: { text: string }[]; error?: { message?: string } };
    if (r.status === 401) throw new Error("Authentication required");
    reply = said.content?.[0]?.text ?? `API Error: ${r.status} ${said.error?.message ?? ""}`;
  }
  else reply = `turn ${lines(p).filter((l) => l.role === "user").length}: ${text}`;
  appendFileSync(p, `${JSON.stringify({ role: "assistant", text: reply })}\n`);
  return reply;
}

async function handle(m: { id?: number; method: string; params: unknown }) {
  const update = (sid: string, update: unknown) => out({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update } });
  if (m.method === "initialize") return out({ jsonrpc: "2.0", id: m.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true } } });
  if (m.method === "session/new") {
    const sid = `fake-${crypto.randomUUID()}`;
    const { cwd, mcpServers } = m.params as { cwd: string; mcpServers: Mcp[] };
    sessions.set(sid, { cwd, mcp: mcpServers ?? [] });
    mkdirSync(dirname(file(cwd, sid)), { recursive: true });
    writeFileSync(file(cwd, sid), "");
    return out({ jsonrpc: "2.0", id: m.id, result: { sessionId: sid } });
  }
  if (m.method === "session/load" && process.env.CLOUD_TS_FAKE_HANG_LOAD) return process.stderr.write("loading\n");
  if (m.method === "session/load") {
    const { sessionId: sid, cwd, mcpServers } = m.params as { sessionId: string; cwd: string; mcpServers: Mcp[] };
    if (!existsSync(file(cwd, sid))) return out({ jsonrpc: "2.0", id: m.id, error: { code: -32002, message: `no transcript for ${sid} in ${cwd}` } });
    sessions.set(sid, { cwd, mcp: mcpServers ?? [] });
    for (const l of lines(file(cwd, sid)))
      update(sid, { sessionUpdate: l.role === "user" ? "user_message_chunk" : "agent_message_chunk", content: { type: "text", text: l.text } });
    return out({ jsonrpc: "2.0", id: m.id, result: {} });
  }
  if (m.method === "session/prompt") {
    const { sessionId: sid, prompt } = m.params as { sessionId: string; prompt: { text: string }[] };
    let text: string;
    try {
      text = await answer(sid, prompt[0]!.text);
    } catch (e) {
      return out({ jsonrpc: "2.0", id: m.id, error: { code: -32000, message: (e as Error).message } });
    }
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
    return out({ jsonrpc: "2.0", id: m.id, result: { stopReason: "end_turn" } });
  }
  if (m.id !== undefined) out({ jsonrpc: "2.0", id: m.id, result: {} });
}

let buf = "";
const reader = Bun.stdin.stream().getReader();
for (;;) {
  const { value: chunk, done } = await reader.read();
  if (done) break;
  buf += new TextDecoder().decode(chunk);
  let i: number;
  while ((i = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, i);
    buf = buf.slice(i + 1);
    if (line.trim()) await handle(JSON.parse(line));
  }
}

export {};
