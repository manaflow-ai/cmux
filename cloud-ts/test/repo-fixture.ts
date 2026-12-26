import { mkdirSync, mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import type { ThreadInfo } from "@cloud-ts/protocol";
import type { start } from "../server/control/src/main.ts";
import type { Plane } from "./plane.ts";

// Shared by the repos and environments tests: local git repositories served over file://.

/** The plane with everything its own tests read; the helpers below take the client's part (`Plane`). */
export type App = Awaited<ReturnType<typeof start>>;

export const tmp = (prefix: string) => realpathSync(mkdtempSync(join(tmpdir(), prefix)));

export function git(cwd: string, ...args: string[]): string {
  // No maintenance: a commit starts it in the background, and its lock file comes and goes while a test looks at `.git`.
  const r = Bun.spawnSync(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "maintenance.auto=false", ...args], {
    cwd,
    env: { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_TERMINAL_PROMPT: "0" },
  });
  if (r.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr.toString()}`);
  return r.stdout.toString().trim();
}

/** A source repository at `<root>/<owner>/<name>` with one commit on `main`. */
export function makeRepo(root: string, owner: string, name: string) {
  const dir = join(root, owner, name);
  mkdirSync(dir, { recursive: true });
  git(dir, "init", "-q", "-b", "main");
  // Let file:// clones use --filter=blob:none, as a hosted remote does.
  git(dir, "config", "uploadpack.allowFilter", "true");
  git(dir, "config", "uploadpack.allowAnySHA1InWant", "true");
  const commit = (file: string, content: string, message = `add ${file}`) => {
    mkdirSync(dirname(join(dir, file)), { recursive: true });
    writeFileSync(join(dir, file), content);
    git(dir, "add", "-A");
    git(dir, "commit", "-q", "-m", message);
    return git(dir, "rev-parse", "HEAD");
  };
  commit("README.md", `# ${name}\n`);
  return { dir, url: `file://${dir}`, commit, git: (...a: string[]) => git(dir, ...a) };
}

export async function until<T>(f: () => T | undefined | null | false | Promise<T | undefined | null | false>, ms = 20_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

export async function api<T = any>(app: Plane, method: string, path: string, body?: unknown): Promise<{ status: number; body: T }> {
  const r = await fetch(`${app.url}${path}`, { method, body: body === undefined ? undefined : JSON.stringify(body) });
  return { status: r.status, body: (await r.json()) as T };
}

export function texts(app: Plane, threadId: string) {
  return app.store
    .events(threadId)
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("");
}

/** Start an echo thread and wait for its first turn to end (or for the thread to fail). */
export async function startThread(app: Plane, body: object): Promise<ThreadInfo> {
  const r = await api<{ thread: ThreadInfo }>(app, "POST", "/v1/threads", { agent: "echo", prompt: "Reply with exactly: ok", ...body });
  return until(() => {
    const t = app.control.getThread(r.body.thread.id)!;
    // `turn_end` comes a moment before the thread is idle again, and a thread that works takes no repository.
    return ((t.marks.turn_end !== undefined && t.status !== "working") || t.status === "error") && t;
  });
}

export function errorOf(app: Plane, threadId: string) {
  return app.store
    .events(threadId)
    .filter((e) => e.ev.t === "error")
    .map((e) => (e.ev as { message: string }).message)
    .join("\n");
}
