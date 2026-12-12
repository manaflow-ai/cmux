import { expect } from "bun:test";
import { existsSync, mkdirSync, readFileSync, readlinkSync, statSync, symlinkSync, truncateSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { FOLDER_MAX_BYTES } from "@cloud-ts/protocol/ext/folder";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { restoreFolder } from "../apps/machine/src/ext/folder.ts";
import { FolderError, isProjectFolder, prepareFolder, uploadFolder } from "../packages/client/src/folder.ts";
import { type BlobIO, sha256 } from "../packages/client/src/move-git.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";
import { git, tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A folder of this computer as a new Cloud chat's working folder: what is packed (git state,
// .gitignore, junk, secrets, the caps), what the machine unpacks, and the whole start through
// the bridge against a control plane on the local driver, whose machine fetches the chunks over
// HTTP as a VM would.

const dir = tempReal("cloud-ts-folders-");
let app: Plane;
const kept: Record<string, string | undefined> = {};

beforeAll(async () => {
  for (const [k, v] of Object.entries({ ECHO_TOKEN_MS: "1" })) {
    kept[k] = process.env[k];
    process.env[k] = v;
  }
  app = await start({ port: 0, dataDir: join(dir, "control"), pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-folders" });
}, 60_000);

afterAll(() => {
  for (const b of bridges) b.close();
  app.stop();
  for (const [k, v] of Object.entries(kept)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  removeDir(dir);
});

/** Chunks in memory: the store between the computer and the machine. */
function memoryBlobs(): BlobIO & { store: Map<string, Uint8Array> } {
  const store = new Map<string, Uint8Array>();
  return {
    store,
    missing: async (shas) => shas.filter((s) => !store.has(s)),
    put: async (sha, d) => {
      expect(sha256(d)).toBe(sha);
      store.set(sha, d.slice());
    },
    get: async (sha) => store.get(sha)!,
  };
}

/** `git status --porcelain`, its leading spaces kept. */
const status = (cwd: string) =>
  Bun.spawnSync(["git", "status", "--porcelain=v1", "--untracked-files=all"], { cwd }).stdout.toString().replace(/\n$/, "");

/** A repository with history, a branch, staged, unstaged and untracked work, and ignored files. */
function workRepo(name: string): string {
  const repo = join(dir, name);
  mkdirSync(join(repo, "src"), { recursive: true });
  git(repo, "init", "-q", "-b", "main");
  writeFileSync(join(repo, ".gitignore"), "node_modules/\ndist/\n*.log\n.env\n");
  writeFileSync(join(repo, "src", "a.ts"), "export const a = 1;\n");
  writeFileSync(join(repo, "README.md"), "# app\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "first");
  writeFileSync(join(repo, "src", "b.ts"), "export const b = 2;\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "second");
  git(repo, "checkout", "-q", "-b", "feat/x");
  // Staged, then changed again (both show), an unstaged change, a deletion, untracked files.
  writeFileSync(join(repo, "src", "a.ts"), "export const a = 10;\n");
  git(repo, "add", "src/a.ts");
  writeFileSync(join(repo, "src", "a.ts"), "export const a = 100;\n");
  writeFileSync(join(repo, "README.md"), "# app\n\nmore\n");
  git(repo, "rm", "-q", "--cached", "src/b.ts");
  writeFileSync(join(repo, "notes.txt"), "untracked\n");
  mkdirSync(join(repo, "src", "new"), { recursive: true });
  writeFileSync(join(repo, "src", "new", "c.ts"), "export const c = 3;\n");
  // Ignored: never leaves.
  mkdirSync(join(repo, "node_modules", "left"), { recursive: true });
  writeFileSync(join(repo, "node_modules", "left", "index.js"), "x\n");
  mkdirSync(join(repo, "dist"), { recursive: true });
  writeFileSync(join(repo, "dist", "out.js"), "x\n");
  writeFileSync(join(repo, "debug.log"), "x\n");
  writeFileSync(join(repo, ".env"), "SECRET=1\n");
  // Not ignored but looks like a secret: stays here and is reported.
  writeFileSync(join(repo, "deploy.pem"), "key\n");
  return repo;
}

async function roundTrip(cwd: string, dest: string, o: { historyMaxBytes?: number } = {}) {
  const io = memoryBlobs();
  const p = await prepareFolder(cwd, o);
  const m = await uploadFolder(io, p);
  await restoreFolder(m, dest, io);
  return { p, m };
}

test("a git folder lands with its branch, history, staged, unstaged and untracked work; ignored files and secrets stay", async () => {
  const repo = workRepo("app");
  const dest = join(dir, "machine1", "app");
  const { p, m } = await roundTrip(repo, dest);
  expect(m).toMatchObject({ name: "app", kind: "git" });
  expect(p.full).toBe(true); // a small repository brings its history
  expect(m.git!.subdir).toBe("");
  expect(m.skipped).toEqual(["deploy.pem"]);

  expect(status(dest)).toBe(status(repo).split("\n").filter((l) => !l.endsWith("deploy.pem")).join("\n"));
  expect(git(dest, "rev-parse", "--abbrev-ref", "HEAD")).toBe("feat/x");
  expect(git(dest, "rev-parse", "HEAD")).toBe(git(repo, "rev-parse", "HEAD"));
  expect(git(dest, "log", "--format=%s")).toBe("second\nfirst");
  expect(git(dest, "diff", "--cached")).toBe(git(repo, "diff", "--cached"));
  expect(git(dest, "diff")).toBe(git(repo, "diff"));
  expect(readFileSync(join(dest, "src", "a.ts"), "utf8")).toBe("export const a = 100;\n");
  expect(readFileSync(join(dest, "src", "b.ts"), "utf8")).toBe("export const b = 2;\n");
  expect(readFileSync(join(dest, "src", "new", "c.ts"), "utf8")).toBe("export const c = 3;\n");
  for (const gone of ["node_modules", "dist", "debug.log", ".env", "deploy.pem"]) expect(existsSync(join(dest, gone))).toBe(false);
  // The folder on this computer is untouched.
  expect(git(repo, "rev-parse", "--abbrev-ref", "HEAD")).toBe("feat/x");
  expect(readFileSync(join(repo, "src", "a.ts"), "utf8")).toBe("export const a = 100;\n");
});

test("a big repository comes shallow, with its remote", async () => {
  const repo = workRepo("shallow");
  git(repo, "remote", "add", "origin", "https://user:secret@github.com/acme/shallow.git");
  const dest = join(dir, "machine2", "shallow");
  // Over the history threshold (64 MB of objects by default).
  const { p, m } = await roundTrip(repo, dest, { historyMaxBytes: 0 });
  expect(p.full).toBe(false);
  expect(m.payload.size).toBeLessThan(1024 * 1024);
  expect(m.git!.remote).toBe("https://github.com/acme/shallow.git");
  expect(git(dest, "remote", "get-url", "origin")).toBe("https://github.com/acme/shallow.git");
  expect(git(dest, "rev-parse", "HEAD")).toBe(git(repo, "rev-parse", "HEAD"));
  expect(git(dest, "rev-parse", "--is-shallow-repository")).toBe("true");
  expect(git(dest, "log", "--format=%s")).toBe("second");
  expect(status(dest)).toBe(status(repo).split("\n").filter((l) => !l.endsWith("deploy.pem")).join("\n"));
}, 60_000);

test("a folder below a repository's top comes alone, with the same name and its own changes", async () => {
  const repo = join(dir, "mono");
  mkdirSync(join(repo, "packages", "web", "src"), { recursive: true });
  mkdirSync(join(repo, "packages", "api"), { recursive: true });
  git(repo, "init", "-q", "-b", "main");
  writeFileSync(join(repo, "packages", "web", "src", "page.tsx"), "page 1\n");
  writeFileSync(join(repo, "packages", "web", ".gitignore"), "out/\n");
  writeFileSync(join(repo, "packages", "api", "api.ts"), "api 1\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "monorepo start");
  const web = join(repo, "packages", "web");
  writeFileSync(join(web, "src", "page.tsx"), "page 2\n");
  writeFileSync(join(web, "src", "new.tsx"), "new\n");
  mkdirSync(join(web, "out"));
  writeFileSync(join(web, "out", "x.js"), "built\n");
  writeFileSync(join(repo, "packages", "api", "api.ts"), "api 2\n"); // outside the folder: stays

  const dest = join(dir, "machine3", "web");
  const { m } = await roundTrip(web, dest);
  expect(m).toMatchObject({ name: "web", kind: "git" });
  expect(m.git!.subdir).toBe("packages/web");
  expect(basename(dest)).toBe("web");
  expect(status(dest)).toBe(" M src/page.tsx\n?? src/new.tsx");
  // The same changes as `git status` in that folder here, which also shows the change outside it.
  expect(Bun.spawnSync(["git", "status", "--porcelain=v1", "--untracked-files=all", "--", "."], { cwd: web }).stdout.toString()).toBe(" M packages/web/src/page.tsx\n?? packages/web/src/new.tsx\n");
  expect(existsSync(join(dest, "out"))).toBe(false);
  expect(existsSync(join(dest, "api.ts"))).toBe(false);
  expect(git(dest, "log", "--format=%s")).toBe("monorepo start");
  expect(git(dest, "rev-parse", "--abbrev-ref", "HEAD")).toBe("main");
});

test("a detached HEAD stays detached; links and executable bits survive, at the top and below it", async () => {
  const repo = join(dir, "detached");
  mkdirSync(join(repo, "tools"), { recursive: true });
  git(repo, "init", "-q", "-b", "main");
  writeFileSync(join(repo, "tools", "run.sh"), "#!/bin/sh\necho run\n", { mode: 0o755 });
  symlinkSync("run.sh", join(repo, "tools", "go"));
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "tools");
  git(repo, "checkout", "-q", "--detach");
  writeFileSync(join(repo, "tools", "more.sh"), "#!/bin/sh\n", { mode: 0o755 });
  for (const [cwd, name] of [[repo, "detached"], [join(repo, "tools"), "tools"]] as const) {
    const dest = join(dir, "machine5", name);
    await roundTrip(cwd, dest);
    expect(Bun.spawnSync(["git", "symbolic-ref", "-q", "HEAD"], { cwd: dest }).exitCode).toBe(1);
    const sub = name === "tools" ? "" : "tools/";
    expect(readlinkSync(join(dest, sub, "go"))).toBe("run.sh");
    expect(statSync(join(dest, sub, "run.sh")).mode & 0o111).toBeGreaterThan(0);
    expect(status(dest)).toBe(`?? ${sub}more.sh`);
  }
});

test("a folder that is no repository comes as its files, minus junk, .gitignore'd files and secrets; nested repositories by their own rules", async () => {
  const f = join(dir, "notes");
  mkdirSync(join(f, "docs", "deep"), { recursive: true });
  writeFileSync(join(f, "todo.md"), "- one\n");
  writeFileSync(join(f, "docs", "deep", "x.txt"), "deep\n");
  writeFileSync(join(f, "run.sh"), "#!/bin/sh\necho hi\n", { mode: 0o755 });
  writeFileSync(join(f, ".gitignore"), "*.tmp\n");
  writeFileSync(join(f, "scratch.tmp"), "x\n");
  writeFileSync(join(f, ".DS_Store"), "x\n");
  writeFileSync(join(f, ".env"), "TOKEN=1\n");
  mkdirSync(join(f, "node_modules", "pkg"), { recursive: true });
  writeFileSync(join(f, "node_modules", "pkg", "i.js"), "x\n");
  mkdirSync(join(f, "__pycache__"));
  writeFileSync(join(f, "__pycache__", "m.pyc"), "x\n");
  // A repository inside: its tracked and untracked files, not what it ignores, not its history.
  const inner = join(f, "tool");
  mkdirSync(inner);
  git(inner, "init", "-q", "-b", "main");
  writeFileSync(join(inner, ".gitignore"), "cache/\n");
  writeFileSync(join(inner, "main.go"), "package main\n");
  git(inner, "add", "-A");
  git(inner, "commit", "-q", "-m", "x");
  writeFileSync(join(inner, "wip.go"), "package main // wip\n");
  mkdirSync(join(inner, "cache"));
  writeFileSync(join(inner, "cache", "c"), "x\n");

  const dest = join(dir, "machine4", "notes");
  const { p, m } = await roundTrip(f, dest);
  expect(m).toMatchObject({ name: "notes", kind: "files" });
  expect(p.paths!.sort()).toEqual([".gitignore", "docs/deep/x.txt", "run.sh", "todo.md", "tool/.gitignore", "tool/main.go", "tool/wip.go"]);
  expect(m.skipped).toEqual([".env"]);
  expect(readFileSync(join(dest, "docs", "deep", "x.txt"), "utf8")).toBe("deep\n");
  expect(readFileSync(join(dest, "tool", "wip.go"), "utf8")).toBe("package main // wip\n");
  expect(Bun.spawnSync([join(dest, "run.sh")]).stdout.toString()).toBe("hi\n");
  for (const gone of ["scratch.tmp", ".DS_Store", ".env", "node_modules", "__pycache__", "tool/cache", "tool/.git"]) expect(existsSync(join(dest, gone))).toBe(false);
});

test("a folder over the cap is refused before anything is sent, git or not", async () => {
  for (const kind of ["files", "git"] as const) {
    const f = join(dir, `huge-${kind}`);
    mkdirSync(f, { recursive: true });
    if (kind === "git") {
      git(f, "init", "-q", "-b", "main");
      writeFileSync(join(f, "a"), "a\n");
      git(f, "add", "-A");
      git(f, "commit", "-q", "-m", "a");
    }
    // Sparse files: big on disk by size, cheap to make. Each under the untracked-file limit.
    const each = 45 * 1024 * 1024;
    for (let i = 0; i * each <= FOLDER_MAX_BYTES; i++) {
      writeFileSync(join(f, `part${i}.bin`), "");
      truncateSync(join(f, `part${i}.bin`), each);
    }
    const e = await prepareFolder(f).catch((x) => x);
    expect(e).toBeInstanceOf(FolderError);
    expect((e as FolderError).code).toBe("too_big");
    expect((e as Error).message).toMatch(new RegExp(`^huge-${kind} holds over \\d+ MB in \\d+ files; a Cloud chat brings at most 268 MB`));
    expect((e as Error).message).toContain(kind === "git" ? "Add the large paths to .gitignore" : "Make it a git repository");
  }
}, 60_000);

test("a chat with no folder picked brings none: the root, the home folder and the temp folder are not project folders", () => {
  expect(isProjectFolder("/")).toBe(false);
  expect(isProjectFolder("/tmp")).toBe(false);
  expect(isProjectFolder(process.env.HOME)).toBe(false);
  expect(isProjectFolder(join(dir, "does-not-exist"))).toBe(false);
  expect(isProjectFolder("github:acme/app")).toBe(false);
  expect(isProjectFolder(dir)).toBe(true);
  // cmux's private folder of a chat in no project (the app's, a dev build's and Nightly's).
  for (const app of ["cmux", "cmux-next", "cmux-next/builds/com.example.debug"]) {
    const agentHome = join(dir, "Library", "Application Support", app, "agent-home", "ws1");
    mkdirSync(agentHome, { recursive: true });
    expect(isProjectFolder(agentHome)).toBe(false);
  }
});

// ---------- through the bridge ----------

const bridges: { close(): void }[] = [];

function bridge(env: Record<string, string> = {}) {
  const updates: (Json & { sessionUpdate: string })[] = [];
  const logs: string[] = [];
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  cmux.onNotify = (method, p) => {
    if (method === "session/update") updates.push(p.update as (typeof updates)[number]);
  };
  const b = new Bridge(peer, {
    baseUrl: app.url,
    token: "tok-folders",
    agent: "echo",
    size: "sm",
    statePath: join(dir, "bridge", "sessions.json"),
    log: (l) => logs.push(l),
    env: { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_HOST: "off", ...env },
  });
  bridges.push(b);
  return { cmux, updates, logs };
}

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 60_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(10)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

test("through the bridge: the chat's folder is the machine's working folder, with the same git status; writes stay there", async () => {
  const repo = workRepo("site");
  git(repo, "remote", "add", "origin", "https://github.com/acme/site.git"); // a GitHub checkout: the folder still comes, not a clone
  const b = bridge();
  await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.cmux.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [] });
  const t0 = performance.now();
  const r = await b.cmux.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "Reply with exactly: here" }] });
  const ms = Math.round(performance.now() - t0);
  expect(r.stopReason).toBe("end_turn");
  const threadId = (r._meta["cmux.cloud"] as { threadId: string }).threadId;
  const t = app.control.getThread(threadId)!;
  expect(t.repo).toBeNull();
  expect(basename(t.cwd!)).toBe("site");
  // The start card saw the folder stage between the machine and the harness, and never before the machine: its steps
  // only go forward, so a folder stage said while this computer read the folder showed the machine's wait as the folder's.
  const stages = b.updates.filter((u) => u.sessionUpdate === "session_info_update").map((u) => ((u._meta as Json)["cmux.cloud"] as { stage: string | null }).stage);
  expect(stages.filter((s, i) => s && s !== stages[i - 1])).toEqual(["prepare", "machine", "folder", "harness"]);
  const sh = async (...cmd: string[]) => (await app.control.exec(t.machineId!, cmd, t.cwd!)).stdout.trim();
  expect((await app.control.exec(t.machineId!, ["git", "status", "--porcelain=v1", "--untracked-files=all"], t.cwd!)).stdout.replace(/\n$/, "")).toBe(status(repo).split("\n").filter((l) => !l.endsWith("deploy.pem")).join("\n"));
  expect(await sh("git", "rev-parse", "--abbrev-ref", "HEAD")).toBe("feat/x");
  expect(await sh("pwd")).toBe(t.cwd!);
  // How the folder came is said in the chat's events, where `cloud status` reads it.
  expect(app.control.events(threadId, 0).map((e) => e.ev).find((ev) => ev.t === "raw" && ev.kind === "folder")).toMatchObject({ data: { mode: "copied" } });
  // A write on the machine stays there.
  await sh("sh", "-c", "echo machine > made-on-machine.txt");
  expect(existsSync(join(repo, "made-on-machine.txt"))).toBe(false);
  await until(() => b.logs.find((l) => l.startsWith("folder site:")));
  console.log(`folder start through the bridge: ${ms} ms to the first reply; ${b.logs.find((l) => l.startsWith("folder site:"))}`);
}, 120_000);

test("through the bridge: with projection off, a folder over the cap is answered in the chat in words and starts nothing", async () => {
  const f = join(dir, "huge-files"); // made above: over the cap
  // Projection on (the default) starts the chat with the folder shown from here: test/projection.test.ts.
  const b = bridge({ CMUX_CLOUD_V2_PROJECTION: "off" });
  await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.cmux.request<{ sessionId: string }>("session/new", { cwd: f, mcpServers: [] });
  const before = app.control.listThreads().length;
  // The chat's own line, and the turn ends: a failed request drew only "ran into a problem" over the words.
  expect(await b.cmux.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "hi" }] })).toMatchObject({ stopReason: "end_turn" });
  const said = b.updates.filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => (u.content as { text: string }).text).join("");
  expect(said).toMatch(/huge-files holds over \d+ MB .* pick a smaller folder/);
  expect(app.control.listThreads().length).toBe(before);
});

test("through the bridge: a folder that fails on the way ends the start with the reason", async () => {
  // The control plane is told the folder failed (as a bridge does when its upload breaks).
  const client = (await import("../packages/client/src/index.ts")).CloudClient;
  const c = new client({ baseUrl: app.url, token: "tok-folders" });
  const t = await c.createThread({ prompt: "hi", agent: "echo", folder: { id: "fd_brokenupload1", name: "x" } });
  await c.call("POST", "/v1/folders/fd_brokenupload1", { error: "the connection dropped" });
  await until(() => app.control.getThread(t.id)!.status === "error");
  const evs = app.control.events(t.id).map((e) => e.ev);
  expect(evs.some((e) => e.t === "error" && /The folder x could not be brought to the machine: the connection dropped/.test(e.message))).toBe(true);
});

test("CMUX_CLOUD_V2_FOLDERS=off: a GitHub checkout names its repository instead", async () => {
  const repo = workRepo("offsite");
  git(repo, "remote", "add", "origin", "https://github.com/acme/offsite.git");
  const b = bridge({ CMUX_CLOUD_V2_FOLDERS: "off" });
  await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.cmux.request<{ sessionId: string; _meta: Json }>("session/new", { cwd: repo, mcpServers: [] });
  // The record names the repository (the clone itself is the repos feature's, tested there).
  const sessions = JSON.parse(readFileSync(join(dir, "bridge", "sessions.json"), "utf8")) as Record<string, Json>;
  expect(sessions[sessionId]).toMatchObject({ repo: { owner: "acme", name: "offsite" } });
});

test("cloud_folder none: a chat with no folder picked brings none, whatever folder cmux opened it in", async () => {
  const repo = workRepo("notmine");
  const b = bridge();
  await b.cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.cmux.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [] });
  await b.cmux.request("session/set_config_option", { sessionId, configId: "cloud_folder", value: "none" });
  const r = await b.cmux.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "Reply with exactly: here" }] });
  expect(r.stopReason).toBe("end_turn");
  const t = app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;
  expect(basename(t.cwd ?? "")).not.toBe("notmine");
  const stages = b.updates.filter((u) => u.sessionUpdate === "session_info_update").map((u) => ((u._meta as Json)["cmux.cloud"] as { stage: string | null }).stage);
  expect(stages).not.toContain("folder");
});
