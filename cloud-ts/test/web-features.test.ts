import { afterAll, beforeAll, expect, test } from "bun:test";
import { rmSync } from "node:fs";
import { join } from "node:path";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { contextFor, filesFor, slugify } from "../server/control/src/features/knowledge.ts";
import { start } from "../server/control/src/main.ts";
import { makeRepo } from "./repo-fixture.ts";

// The web workstream's features (projects, activity, knowledge) and the page shell, against a
// real control plane with the local driver and the echo agent.

let app: Awaited<ReturnType<typeof start>>;
const dataDir = `/tmp/cloud-ts-webfeat-${process.pid}`;
// A thread's repo is really cloned on its machine (features/repos.ts), so the repo is a real one.
const site = makeRepo(`${dataDir}-src`, "acme", "site");

beforeAll(async () => {
  site.commit("README.md", "site\n");
  app = await start({ port: 0, dataDir, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
});
afterAll(() => {
  app.stop();
  rmSync(dataDir, { recursive: true, force: true });
  rmSync(`${dataDir}-src`, { recursive: true, force: true });
});

const api = async <T>(method: string, path: string, body?: unknown) => {
  const r = await fetch(`${app.url}${path}`, { method, body: body === undefined ? undefined : JSON.stringify(body) });
  return { status: r.status, json: (await r.json().catch(() => null)) as T };
};

async function until<T>(f: () => T | undefined | false | Promise<T | undefined | false>, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

async function run(body: object): Promise<ThreadInfo> {
  const r = await api<{ thread: ThreadInfo }>("POST", "/v1/threads", { agent: "echo", ...body });
  return until(() => {
    const t = app.control.getThread(r.json.thread.id)!;
    return t.marks.turn_end !== undefined && t;
  });
}

const text = (id: string) =>
  app.store
    .events(id)
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("");

test("the shell is served for every page path, and its script loads", async () => {
  for (const path of ["/", "/t/th_x", "/app/machines", "/app/settings/tokens"]) {
    const r = await fetch(`${app.url}${path}`);
    expect(r.status).toBe(200);
    const html = await r.text();
    expect(html).toContain('<div id="root">');
    const src = /<script[^>]+src="([^"]+)"/.exec(html)?.[1];
    expect(src).toBeTruthy();
    if (path === "/") expect((await fetch(new URL(src!, app.url))).status).toBe(200);
  }
});

test("the static build keeps heavy pages out of the first script", async () => {
  // Bun.serve's HTML route inlines dynamic imports; the deployed app is this split build.
  const out = await Bun.build({ entrypoints: [join(import.meta.dir, "../apps/web/index.html")], splitting: true, minify: true });
  expect(out.success).toBe(true);
  const scripts = out.outputs.filter((o) => o.path.endsWith(".js"));
  const entry = scripts.find((o) => o.kind === "entry-point")!;
  const code = await entry.text();
  expect(code).toContain("What should the agent do?"); // the landing page paints from the first script
  expect(code).not.toContain("Needs your approval"); // the chat view is its own chunk
  expect(code).not.toContain("Take snapshot"); // so is machine detail
  expect(scripts.length).toBeGreaterThan(8);
});

test("a route that is not on this server answers a plain 404 (the app shows 'not available')", async () => {
  const r = await fetch(`${app.url}/v1/no-such-feature`);
  expect(r.status).toBe(404);
  expect(await r.text()).toBe("not found");
});

test("projects: a thread in a repo joins that repo's project; threads can be moved", async () => {
  const t = await run({ prompt: "Reply with exactly: ok", repo: { url: site.url, owner: "Acme", name: "site" } });
  const list = await api<{ projects: { id: string; name: string; threadCount: number; repo: { owner: string; name: string } | null }[] }>("GET", "/v1/projects");
  const p = list.json.projects.find((x) => x.repo?.name === "site")!;
  expect(p).toMatchObject({ name: "site", threadCount: 1 });
  expect(app.control.getThread(t.id)!.projectId).toBe(p.id);
  // The same repo again, in another case: the same project.
  await run({ prompt: "Reply with exactly: ok", repo: { url: site.url, owner: "acme", name: "SITE" } });
  expect((await api<{ projects: { threadCount: number }[] }>("GET", "/v1/projects")).json.projects.filter((x) => x.threadCount === 2)).toHaveLength(1);

  const made = await api<{ project: { id: string } }>("POST", "/v1/projects", { name: "Scratch" });
  expect((await api("POST", `/v1/threads/${t.id}/project`, { projectId: made.json.project.id })).status).toBe(200);
  expect(app.control.getThread(t.id)!.projectId).toBe(made.json.project.id);
  expect((await api("POST", `/v1/threads/${t.id}/project`, { projectId: "pr_missing" })).status).toBe(404);
  expect((await api<{ project: { name: string } }>("PATCH", `/v1/projects/${made.json.project.id}`, { name: "Sandbox" })).json.project.name).toBe("Sandbox");
  expect((await api("DELETE", `/v1/projects/${made.json.project.id}`)).status).toBe(200);
  expect(app.control.getThread(t.id)!.projectId).toBeNull();
});

test("activity: threads and finished turns show up newest first, with paging", async () => {
  const t = await run({ prompt: "Reply with exactly: ok", title: "Feed me" });
  type Feed = { items: { id: number; kind: string; threadId: string; title: string }[]; nextBefore: number | null };
  const feed = await until(async () => {
    const f = (await api<Feed>("GET", "/v1/activity?limit=100")).json;
    return f.items.some((i) => i.threadId === t.id && i.kind === "turn.finished") && f;
  });
  const mine = feed.items.filter((i) => i.threadId === t.id);
  expect(mine.map((i) => i.kind)).toEqual(["turn.finished", "thread.created"]);
  expect(mine[0]!.title).toBe("Feed me");
  const page = (await api<Feed>("GET", "/v1/activity?limit=1")).json;
  expect(page.items).toHaveLength(1);
  expect(page.nextBefore).toBe(page.items[0]!.id);
  const older = (await api<Feed>("GET", `/v1/activity?limit=1&before=${page.nextBefore}`)).json;
  expect(older.items[0]!.id).toBeLessThan(page.items[0]!.id);
});

test("knowledge: enabled documents and skills reach a new thread as a preamble and as files", async () => {
  expect(slugify("Deploy Runbook!")).toBe("deploy-runbook");
  expect(contextFor([])).toBe("");
  expect(filesFor([{ kind: "skill", name: "Notes", slug: "notes", description: "d", body: "b" }]).map((f) => f.path)).toEqual(["knowledge/skills/notes/SKILL.md", ".claude/skills/notes/SKILL.md"]);

  type Item = { id: string; slug: string; enabled: boolean };
  const doc = (await api<{ item: Item }>("POST", "/v1/knowledge", { name: "House rules", body: "Always say PINEAPPLE." })).json.item;
  const skill = (await api<{ item: Item }>("POST", "/v1/knowledge", { kind: "skill", name: "Release notes", description: "Use when writing release notes", body: "Step 1." })).json.item;
  const off = (await api<{ item: Item }>("POST", "/v1/knowledge", { name: "Old", body: "NEVERSEEN", enabled: false })).json.item;
  expect(doc.slug).toBe("house-rules");
  expect((await api<{ items: Item[] }>("GET", "/v1/knowledge?kind=skill")).json.items.map((i) => i.id)).toEqual([skill.id]);
  const preview = (await api<{ context: string; files: string[] }>("GET", "/v1/knowledge/preview")).json;
  expect(preview.context).toContain("Always say PINEAPPLE.");
  expect(preview.context).toContain("release-notes: Use when writing release notes");
  expect(preview.context).not.toContain("NEVERSEEN");
  expect(preview.files).toContain("knowledge/house-rules.md");

  const t = await run({ prompt: "hello there" });
  // The echo agent answers with what it was given: the preamble, then the person's words.
  expect(text(t.id)).toContain("Always say PINEAPPLE.");
  expect(text(t.id)).toEndWith("hello there");
  // What the person sees as their message is only what they wrote.
  const first = app.store.events(t.id)[0]!.ev as { t: string; text: string; content?: unknown };
  expect([first.t, first.text, first.content]).toEqual(["user", "hello there", undefined]);
  const cat = await app.control.exec(t.machineId!, ["/bin/cat", "knowledge/house-rules.md", "knowledge/skills/release-notes/SKILL.md"]);
  expect(cat.stdout).toContain("Always say PINEAPPLE.");
  expect(cat.stdout).toContain("description: Use when writing release notes");

  // Turned off and deleted items stop reaching threads.
  await api("PUT", `/v1/knowledge/${doc.id}`, { enabled: false });
  await api("DELETE", `/v1/knowledge/${skill.id}`);
  await api("DELETE", `/v1/knowledge/${off.id}`);
  const t2 = await run({ prompt: "Reply with exactly: ok" });
  expect(text(t2.id)).toBe("ok");
});
