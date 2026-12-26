import { expect } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { profileToml } from "../apps/cmux-bridge/src/cli.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";

// Move to Cloud and Bring Back through a real cmux agent daemon (acpmux), in its own home: a
// local chat on a harness of the daemon (the fake that keeps a transcript as Claude Code does),
// moved with `cmux-cloud-v2 move`, continued in the Cloud chat the daemon opens on the
// `cloud-v2` harness, and brought back to the same local chat.
//
// Runs only when CMUX_ACPMUX_BIN names an acpmux binary, as test/cmux-daemon.test.ts does.

const BIN = process.env.CMUX_ACPMUX_BIN;
const CLI = resolve(import.meta.dir, "../apps/cmux-bridge/src/cli.ts");
const base = `/tmp/cv2m-${process.pid}`;
let dir = base;
let app: Plane;
let daemon: ReturnType<typeof Bun.spawn> | undefined;
const kept = process.env.CLOUD_TS_CLAUDE_ACP;
const at = (...p: string[]) => join(dir, ...p);

async function until<T>(f: () => T | undefined | false | Promise<T | undefined | false>, ms = 120_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(20)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

type Event = { kind: string; msg: any };

async function connect() {
  let next = 1;
  let buf = "";
  const waits = new Map<number, { res: (v: any) => void; rej: (e: Error) => void }>();
  const events: Event[] = [];
  const sock = await Bun.connect({
    unix: at("home", "acpmux.sock"),
    socket: {
      data(_s, d) {
        buf += d.toString();
        for (let i = buf.indexOf("\n"); i >= 0; i = buf.indexOf("\n")) {
          const line = buf.slice(0, i);
          buf = buf.slice(i + 1);
          if (!line.trim()) continue;
          const m = JSON.parse(line);
          if (m.method === "_acpmux/event") events.push(m.params as Event);
          if (m.id === undefined || m.method !== undefined) continue;
          const w = waits.get(m.id);
          waits.delete(m.id);
          if (m.error) w?.rej(new Error(`${m.error.message} ${JSON.stringify(m.error.data ?? {})}`));
          else w?.res(m.result);
        }
      },
    },
  });
  const request = <T = any>(method: string, params: unknown) =>
    new Promise<T>((res, rej) => {
      const id = next++;
      waits.set(id, { res, rej });
      sock.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  await request("initialize", { protocolVersion: 1, clientInfo: { name: "cmux-react-agent-pane", version: "1" }, clientCapabilities: {}, _meta: { acpmux: {} } });
  const texts = (kind: string, list: Event[] = events) => list.filter((e) => e.kind === kind).map((e) => e.msg.params.update.content.text as string);
  const prompt = async (sessionId: string, text: string) => {
    events.length = 0;
    const r = await request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text }], _meta: { acpmux: { promptId: crypto.randomUUID() } } });
    expect(r.stopReason).toBe("end_turn");
    // The answer to the prompt and the text's event are written apart: the text can come a moment later.
    await until(() => texts("agent_message_chunk").length > 0, 10_000);
    return texts("agent_message_chunk").join("");
  };
  return { request, events, texts, prompt, close: () => sock.end() };
}

/** `cmux-cloud-v2 <args> --json`, with the settings the harness profile gives the bridge. */
async function cli(...args: string[]) {
  const p = Bun.spawn(["bun", CLI, ...args, "--json", "--socket", at("home", "acpmux.sock")], {
    env: { ...process.env, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_STATE: at("state"), CMUX_CLOUD_V2_HARNESS_HOME: at("lh"), CMUX_CLOUD_V2_LOCAL_AGENTS: "fake-local=claude" },
    stdout: "pipe",
    stderr: "pipe",
  });
  const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  const line = out.trim().split("\n").at(-1) ?? "";
  if (!line.startsWith("{")) throw new Error(`cmux-cloud-v2 ${args.join(" ")}: ${out} ${err}`);
  return { code: p.exitCode, ...JSON.parse(line) };
}

function git(cwd: string, ...args: string[]) {
  const r = spawnSync("git", ["-c", "user.name=me", "-c", "user.email=me@example.invalid", ...args], { cwd, encoding: "utf8" });
  if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr}`);
}

beforeAll(async () => {
  if (!BIN) return;
  mkdirSync(base, { recursive: true });
  dir = realpathSync(base);
  const fake = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  process.env.CLOUD_TS_CLAUDE_ACP = fake;
  for (const d of ["home", "repo", "lh", "xdg/cmux-next/harnesses", "xdg/cmux/harnesses"]) mkdirSync(at(d), { recursive: true });
  git(at("repo"), "init", "-q", "-b", "main");
  writeFileSync(at("repo", "a.txt"), "a1\n");
  git(at("repo"), "add", "-A");
  git(at("repo"), "commit", "-q", "-m", "first");
  writeFileSync(at("repo", "a.txt"), "a2 unstaged\n");
  app = await start({ port: 0, dataDir: at("control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  // The local harness: the fake, with its transcripts under a home of its own.
  writeFileSync(at("local.sh"), `#!/bin/sh\nexec ${fake}\n`);
  chmodSync(at("local.sh"), 0o755);
  const local = `schema = 1\nid = "fake-local"\nname = "Fake local"\nprotocol = "acp"\ncommand = "${at("local.sh")}"\nargs = []\nfamily = "claude"\n\n[env]\nCLOUD_TS_HOME = "${at("lh")}"\nBUN_OPTIONS = ""\n\n[capabilities]\nresume = true\n`;
  const v2 = profileToml({
    url: app.url,
    agent: "claude",
    state: at("state"),
    debug: at("bridge.log"),
    env: { CMUX_CLOUD_V2_HARNESS_HOME: at("lh"), CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_HOST: "off", CMUX_CLOUD_V2_LOCAL_AGENTS: "fake-local=claude" },
  });
  for (const name of ["cmux-next", "cmux"]) {
    for (const [file, text] of [["fake-local.toml", local], ["cloud-v2.toml", v2]] as const) {
      writeFileSync(at("xdg", name, "harnesses", file), text);
      chmodSync(at("xdg", name, "harnesses", file), 0o600);
    }
  }
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(process.env)) if (v !== undefined && !k.startsWith("ACPMUX_")) env[k] = v;
  daemon = Bun.spawn([BIN, "daemon", "run"], {
    cwd: at("repo"),
    env: { ...env, BUN_OPTIONS: "", XDG_CONFIG_HOME: at("xdg"), ACPMUX_HOME: at("home"), ACPMUX_SOCKET: at("home", "acpmux.sock") },
    stdin: "ignore",
    stdout: "ignore",
    stderr: Bun.file(at("daemon.log")),
  });
  await until(() => existsSync(at("home", "acpmux.sock")) && connect().then((c) => (c.close(), true)).catch(() => false));
}, 180_000);

afterAll(async () => {
  if (!BIN) return;
  daemon?.kill("SIGTERM");
  await daemon?.exited;
  app.stop();
  if (kept === undefined) delete process.env.CLOUD_TS_CLAUDE_ACP;
  else process.env.CLOUD_TS_CLAUDE_ACP = kept;
  rmSync(base, { recursive: true, force: true });
}, 60_000);

test.skipIf(!BIN)(
  "a local chat of the cmux agent daemon moves to Cloud v2 and back: same session, folder both ways",
  async () => {
    const page = await connect();
    const repo = at("repo");
    const local = (await page.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [], _meta: { acpmux: { harness: "fake-local" } } })).sessionId;
    await page.request("_acpmux/attach", { sessionId: local, eventStream: true });
    expect(await page.prompt(local, "the word is heron")).toBe("turn 1: the word is heron");

    // Move to Cloud: the daemon stops the local harness and opens a chat on the cloud-v2 harness.
    const up = await cli("move", "--session", local, "--on", "cloud");
    expect(up).toMatchObject({ code: 0, status: "moved", place: "cloud", policy: "cloud", local });
    expect(up.threadId).toMatch(/^th_/);
    const cloud = up.cloudSession as string;
    const sessions = (await page.request<{ sessions: { sessionId: string; harness: string; state?: string }[] }>("_acpmux/sessions", {})).sessions;
    expect(sessions.find((s) => s.sessionId === cloud)?.harness).toBe("cloud-v2");
    // The folder is on the machine with its uncommitted change.
    const thread = app.control.getThread(up.threadId)!;
    expect((await app.control.exec(thread.machineId!, ["cat", "a.txt"], thread.cwd!)).stdout).toBe("a2 unstaged\n");
    // The Cloud chat shows the conversation so far, and the same harness session goes on in it.
    const attached = await page.request<{ events: Event[] }>("_acpmux/attach", { sessionId: cloud, eventStream: true });
    await until(() => [...page.texts("agent_message_chunk", attached.events), ...page.texts("agent_message_chunk")].includes("turn 1: the word is heron"));
    expect(await page.prompt(cloud, "and now in cloud")).toBe("turn 2: and now in cloud");
    expect(await page.prompt(cloud, "write cloud.txt made in cloud")).toBe("wrote cloud.txt");
    // Asked again, nothing moves.
    expect(await cli("move", "--session", local, "--on", "cloud")).toMatchObject({ code: 0, status: "already" });

    // Bring Back refuses while the folder here changed, naming the file; nothing changes.
    writeFileSync(join(repo, "a.txt"), "edited here meanwhile\n");
    const refused = await cli("move", "--session", cloud, "--on", "local");
    expect(refused).toMatchObject({ code: 1, error: { code: "conflict", files: ["a.txt"] } });
    expect(existsSync(join(repo, "cloud.txt"))).toBe(false);
    // With --force it comes home; the old state is kept under a ref.
    const back = await cli("move", "--session", cloud, "--on", "local", "--force");
    expect(back).toMatchObject({ code: 0, status: "moved", place: "local", policy: "here" });
    expect(back.backupRef).toMatch(/^refs\/cmux\/move\/before\//);
    expect(readFileSync(join(repo, "cloud.txt"), "utf8")).toBe("made in cloud\n");
    expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("a2 unstaged\n");
    // The same local chat goes on, its harness holding the turns made in Cloud.
    expect(await page.prompt(local, "home again")).toBe("turn 4: home again");
    // The Cloud chat says where the chat runs now.
    await expect(page.prompt(cloud, "hello?")).rejects.toThrow(/runs on this computer now/);

    // AutoCloud by command: set to auto, a sleep notice moves it, a wake notice brings it home.
    expect(await cli("move", "--session", local, "--on", "auto")).toMatchObject({ code: 0, status: "set", policy: "auto", place: "local" });
    expect((await cli("presence", "--state", "sleeping")).actions).toMatchObject([{ action: "move_to_cloud" }]);
    expect(await page.prompt(cloud, "while away")).toBe("turn 5: while away");
    expect((await cli("presence", "--state", "awake")).actions).toMatchObject([{ action: "bring_back" }]);
    expect(await page.prompt(local, "awake")).toBe("turn 6: awake");
    page.close();
  },
  600_000,
);

test.skipIf(!BIN)(
  "a moved chat shows its history when the daemon already holds a warm Cloud session for the folder",
  async () => {
    const page = await connect();
    const repo = at("warm");
    mkdirSync(repo, { recursive: true });
    git(repo, "init", "-q", "-b", "main");
    writeFileSync(join(repo, "a.txt"), "a1\n");
    git(repo, "add", "-A");
    git(repo, "commit", "-q", "-m", "first");
    const local = (await page.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [], _meta: { acpmux: { harness: "fake-local" } } })).sessionId;
    await page.request("_acpmux/attach", { sessionId: local, eventStream: true });
    expect(await page.prompt(local, "the word is wren")).toBe("turn 1: the word is wren");
    await page.request("_acpmux/rename", { sessionId: local, newName: "find-the-wren" });
    // What a new Cloud chat somebody is about to open, or the one opened last, leaves behind.
    const warmed = await page.request("_acpmux/prewarm", { harness: "cloud-v2", cwd: repo, wait: true });
    expect(warmed).toMatchObject({ accepted: true, superseded: false });

    const up = await cli("move", "--session", local, "--on", "cloud");
    expect(up).toMatchObject({ code: 0, status: "moved", place: "cloud" });
    // Nobody is signed in here: the chat's past must not wait for a sign-in (25 s) that a load at cmux's start waits for.
    expect(up.steps.find((s: { step: string }) => s.step === "show_in_cloud_chat").ms).toBeLessThan(15_000);
    const cloud = up.cloudSession as string;
    page.events.length = 0;
    const attached = await page.request<{ events: Event[] }>("_acpmux/attach", { sessionId: cloud, eventStream: true });
    const shown = () => [...page.texts("agent_message_chunk", attached.events), ...page.texts("agent_message_chunk")];
    await until(() => shown().includes("turn 1: the word is wren"), 20_000);
    // The person's own words are drawn from `user_message` alone, and the chat keeps a name from them.
    const said = attached.events.filter((e) => e.kind === "user_message").map((e) => (e.msg as { text?: string }).text);
    expect(said).toEqual(["the word is wren"]);
    const listed = (await page.request<{ sessions: { sessionId: string; title?: string }[] }>("_acpmux/sessions", {})).sessions;
    // It keeps the name the person knows it by, not its first message.
    expect(listed.find((s) => s.sessionId === cloud)?.title).toBe("find-the-wren");
    expect(await page.prompt(cloud, "and now in cloud")).toBe("turn 2: and now in cloud");
    page.close();
  },
  300_000,
);
