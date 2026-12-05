import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { rmSync } from "node:fs";
import { join, resolve } from "node:path";
import type { FromControl, ThreadInfo } from "@cloud-ts/protocol";
import type { EnvironmentInfo } from "@cloud-ts/protocol/ext/env";
import { environments } from "../server/control/src/features/environments.ts";
import { repos } from "../server/control/src/features/repos.ts";
import { start } from "../server/control/src/main.ts";
import { type App, api, errorOf, makeRepo, startThread, tmp, until } from "./repo-fixture.ts";

// A value set on a Cloud v2 environment, end to end over the local driver: written the way the app writes it
// (the daemon's environments_v2.rs sends the editor's saves as `setEnv` and `removeEnv`), it reaches the
// chat's agent (the fake ACP harness answers `env NAME` from its own process environment) and the chat's
// terminal (a real shell on the machine), and a removed one reaches neither.

setDefaultTimeout(90_000);

let app: App;
const root = tmp("cloud-ts-env-machine-");
const src = makeRepo(join(root, "src"), "acme", "service");
const saved = { acp: process.env.CLOUD_TS_CLAUDE_ACP, shell: process.env.SHELL };

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  // A plain shell: the developer's login profile has no say in what the terminal prints.
  process.env.SHELL = "/bin/sh";
  app = await start({ port: 0, dataDir: join(root, "data"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [environments, repos] });
});
afterAll(() => {
  app.stop();
  for (const [k, v] of [["CLOUD_TS_CLAUDE_ACP", saved.acp], ["SHELL", saved.shell]] as const) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  rmSync(root, { recursive: true, force: true });
});

type EnvBody = { environment: EnvironmentInfo };
let kept: ThreadInfo;

/** One turn of the fake agent in a thread; resolves with its last answer. */
async function ask(thread: ThreadInfo, text: string): Promise<string> {
  const events = () => app.store.events(thread.id).map((e) => e.ev);
  const before = events().filter((e) => e.t === "turn_end").length;
  expect((await api(app, "POST", `/v1/threads/${thread.id}/prompt`, { text })).status).toBeLessThan(300);
  await until(() => events().filter((e) => e.t === "turn_end").length > before);
  return (events().filter((e) => e.t === "text").at(-1) as { text: string }).text;
}

/** Opens the chat's terminal as the app does (`term.open` with its thread), runs one line, and returns what it printed. */
async function shell(thread: ThreadInfo, line: string): Promise<string> {
  const ws = new WebSocket(`${app.url.replace("http", "ws")}/v1/live`);
  const termId = `term-${crypto.randomUUID()}`;
  let out = "";
  ws.onmessage = (m) => {
    const msg = JSON.parse(m.data as string) as FromControl;
    if (msg.op === "term.data" && msg.termId === termId) out += Buffer.from(msg.data, "base64").toString("utf8");
  };
  await new Promise<void>((res) => (ws.onopen = () => res()));
  try {
    ws.send(JSON.stringify({ op: "term.open", machineId: thread.machineId, threadId: thread.id, termId, cols: 120, rows: 30 }));
    const input = (s: string) => ws.send(JSON.stringify({ op: "term.input", termId, data: Buffer.from(s).toString("base64") }));
    // Markers around the answer, so the echoed command line never counts as the answer.
    input(`printf '<%s>\\n' "${line}"\n`);
    const m = await until(() => /<([^>\n]*)>\r?\n/.exec(out.replace(/printf[^\n]*\n/g, "")));
    return m[1]!;
  } finally {
    ws.send(JSON.stringify({ op: "term.close", termId }));
    ws.close();
  }
}

test("a value set like the app sets it reaches the chat's agent and its terminal; a removed one neither", async () => {
  const made = await api<EnvBody>(app, "POST", "/v1/environments", { name: "service", repo: { url: src.url }, setup: "" });
  expect(made.status).toBe(200);
  const id = made.body.environment.id;
  await until(async () => (await api<EnvBody>(app, "GET", `/v1/environments/${id}`)).body.environment.status === "ready");

  // The editor's save of one write-only variable (`set_secrets` → `setEnv`), then of another.
  const value = `v2-${crypto.randomUUID()}`;
  expect((await api<EnvBody>(app, "PATCH", `/v1/environments/${id}`, { setEnv: { E2E_TOKEN: value } })).body.environment.envKeys).toEqual(["E2E_TOKEN"]);
  expect((await api<EnvBody>(app, "PATCH", `/v1/environments/${id}`, { setEnv: { E2E_KEPT: "kept" } })).body.environment.envKeys.sort()).toEqual(["E2E_KEPT", "E2E_TOKEN"]);

  const a = await startThread(app, { agent: "claude", environmentId: id, prompt: "hello" });
  expect(errorOf(app, a.id)).toBe("");
  expect(await ask(a, "env E2E_TOKEN")).toBe(`E2E_TOKEN=${value}`);
  expect(await shell(a, "$E2E_TOKEN")).toBe(value);
  expect(await shell(a, "$E2E_KEPT")).toBe("kept");

  // Removed in the editor (`remove_secrets` → `removeEnv`): a new chat's agent and terminal no longer have it.
  expect((await api<EnvBody>(app, "PATCH", `/v1/environments/${id}`, { removeEnv: ["E2E_TOKEN"] })).body.environment.envKeys).toEqual(["E2E_KEPT"]);
  const b = await startThread(app, { agent: "claude", environmentId: id, prompt: "hello" });
  expect(errorOf(app, b.id)).toBe("");
  expect(await ask(b, "env E2E_TOKEN")).toBe("E2E_TOKEN=");
  expect(await shell(b, "${E2E_TOKEN:-unset}")).toBe("unset");
  expect(await shell(b, "$E2E_KEPT")).toBe("kept");
  kept = b;
});

test("the environment's values come back for its thread when the machine has to load the session again", () => {
  // What the control plane hands a machine that lost the session (and the chat's terminal): the feature's `sessionEnv`.
  expect(environments.sessionEnv!(app.control.getThread(kept.id)!, app.control.ctx)).toEqual({ E2E_KEPT: "kept" });
});
