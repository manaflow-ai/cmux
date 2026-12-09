import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { defaultRepoDir, ensureRepo } from "../apps/machine/src/ext/repo.ts";
import type { RepoCdResponse, RepoListResponse } from "@cloud-ts/protocol/ext/repo";
import { environments } from "../server/control/src/features/environments.ts";
import { gitCredentialProviders, repos, resolveRepo } from "../server/control/src/features/repos.ts";
import { start } from "../server/control/src/main.ts";
import { type App, api, errorOf, git, makeRepo, startThread, texts, tmp, until } from "./repo-fixture.ts";

setDefaultTimeout(60_000);

let app: App;
const root = tmp("cloud-ts-repos-");
const src = makeRepo(join(root, "src"), "acme", "widgets");
const other = makeRepo(join(root, "src"), "acme", "gadgets");
let mainHead = "";
let featureHead = "";

beforeAll(async () => {
  mainHead = src.commit("main.txt", "on main\n");
  src.git("checkout", "-q", "-b", "feature");
  featureHead = src.commit("feature.txt", "on feature\n");
  src.git("tag", "v1");
  src.git("checkout", "-q", "main");
  app = await start({
    port: 0,
    dataDir: join(root, "data"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
  });
});
afterAll(() => {
  app.stop();
  rmSync(root, { recursive: true, force: true });
});

test("a thread starts in a clone of its repo, on the default branch", async () => {
  const t = await startThread(app, { repo: { url: src.url } });
  expect(errorOf(app, t.id)).toBe("");
  expect(texts(app, t.id)).toBe("ok");
  expect(t.cwd!.endsWith(join("repos", "acme", "widgets"))).toBe(true);
  expect(readFileSync(join(t.cwd!, "main.txt"), "utf8")).toBe("on main\n");
  expect(git(t.cwd!, "rev-parse", "HEAD")).toBe(mainHead);
  // The thread's repo is filled in for clients, and the session really runs in the checkout.
  expect(t.repo).toMatchObject({ owner: "acme", name: "widgets", ref: "main" });
  const l = await api<RepoListResponse>(app, "GET", `/v1/machines/${t.machineId}/repos`);
  expect(l.body.sessions.find((s) => s.sessionId === t.sessionId)?.cwd).toBe(t.cwd!);
  expect(l.body.repos).toEqual([{ dir: join("repos", "acme", "widgets"), cwd: t.cwd!, url: src.url, head: mainHead, branch: "main" }]);
  // A progress card in the thread's log.
  const card = app.store.events(t.id).filter((e) => e.ev.t === "tool");
  expect(card.map((e) => (e.ev as { status: string }).status)).toEqual(["running", "done"]);
});

test("the clone is blobless: history is there, file contents come on demand", async () => {
  const t = await startThread(app, { repo: { url: src.url } });
  expect(git(t.cwd!, "config", "--get", "remote.origin.partialclonefilter")).toBe("blob:none");
  expect(git(t.cwd!, "rev-list", "--count", "HEAD")).toBe("2");
});

test("a branch, a tag and a commit can be asked for", async () => {
  const a = await startThread(app, { repo: { url: src.url, ref: "feature" } });
  expect(errorOf(app, a.id)).toBe("");
  expect(git(a.cwd!, "rev-parse", "--abbrev-ref", "HEAD")).toBe("feature");
  expect(readFileSync(join(a.cwd!, "feature.txt"), "utf8")).toBe("on feature\n");

  const b = await startThread(app, { repo: { url: src.url, ref: "v1" } });
  expect(git(b.cwd!, "rev-parse", "HEAD")).toBe(featureHead);

  const c = await startThread(app, { repo: { url: src.url, ref: mainHead } });
  expect(git(c.cwd!, "rev-parse", "HEAD")).toBe(mainHead);
  expect(existsSync(join(c.cwd!, "feature.txt"))).toBe(false);
});

test("a second thread on the same machine reuses the checkout, and a new branch is fetched", async () => {
  const a = await startThread(app, { repo: { url: src.url } });
  src.git("checkout", "-q", "-b", "later");
  const laterHead = src.commit("later.txt", "later\n");
  src.git("checkout", "-q", "main");
  const b = await startThread(app, { machineId: a.machineId, repo: { url: src.url, ref: "later" } });
  expect(errorOf(app, b.id)).toBe("");
  expect(b.cwd).toBe(a.cwd!);
  expect(git(b.cwd!, "rev-parse", "HEAD")).toBe(laterHead);
  const titles = app.store
    .events(b.id)
    .filter((e) => e.ev.t === "tool")
    .map((e) => (e.ev as { title: string }).title);
  expect(titles.at(-1)).toBe("Use acme/widgets @ later");
});

test("cd: an existing thread moves into a repo and answers there", async () => {
  const t = await startThread(app, {});
  // No folder was asked for: the thread is in the folder the machine made for it (said with session.ready).
  expect(t.cwd).toContain("/chats/");
  const r = await api<RepoCdResponse>(app, "POST", `/v1/threads/${t.id}/repo`, {
    repo: { url: other.url },
    prompt: "Reply with exactly: moved",
  });
  expect(r.status).toBe(200);
  expect(r.body.checkout.reused).toBe(false);
  expect(r.body.thread.cwd).toBe(r.body.checkout.cwd);
  expect(r.body.thread.repo).toMatchObject({ owner: "acme", name: "gadgets" });
  await until(() => texts(app, t.id) === "okmoved");
  const l = await api<RepoListResponse>(app, "GET", `/v1/machines/${t.machineId}/repos`);
  expect(l.body.sessions.filter((s) => s.sessionId === t.sessionId)).toEqual([{ sessionId: t.sessionId, cwd: r.body.checkout.cwd }]);
  // The moved session keeps taking prompts.
  await until(() => app.control.getThread(t.id)!.status === "idle");
  await app.control.prompt(t.id, "Reply with exactly: again");
  await until(() => texts(app, t.id) === "okmovedagain");

  expect((await api(app, "POST", "/v1/threads/nope/repo", { repo: { url: other.url } })).status).toBe(404);
  expect((await api(app, "POST", `/v1/threads/${t.id}/repo`, { repo: {} })).status).toBe(400);
});

test("a clone that fails ends the thread with the error", async () => {
  const t = await startThread(app, { repo: { url: `file://${join(root, "missing")}` } });
  expect(t.status).toBe("error");
  expect(errorOf(app, t.id)).toContain("clone failed");
  const u = await startThread(app, { repo: { url: "ext::sh -c 'touch /tmp/pwned'" } });
  expect(errorOf(app, u.id)).toContain("repo url must be");
  const v = await startThread(app, { repo: { url: src.url, ref: "--upload-pack=x" } });
  expect(errorOf(app, v.id)).toContain("bad ref");
});

test("owner + name resolve through the URL template", () => {
  expect(resolveRepo({ owner: "acme", name: "widgets", ref: "dev" }, { CLOUD_TS_REPO_URL_TEMPLATE: "file:///srv/{owner}/{name}" })).toEqual({
    url: "file:///srv/acme/widgets",
    owner: "acme",
    name: "widgets",
    ref: "dev",
  });
  expect(resolveRepo({ url: "git@example.com:acme/widgets.git" }, {})).toMatchObject({ owner: "acme", name: "widgets" });
  expect(() => resolveRepo({ owner: "../x", name: "y" }, {})).toThrow();
  expect(defaultRepoDir("https://example.com/acme/widgets.git")).toBe(join("repos", "acme", "widgets"));
  expect(defaultRepoDir("git@example.com:acme/widgets")).toBe(join("repos", "acme", "widgets"));
});

// ---- the machine side on its own: credentials, updates, clone modes ----

/** The source repo over HTTP with basic auth (git's "dumb" protocol: static files). */
function serveWithAuth(token: string) {
  const bare = join(root, "http", "acme", "widgets.git");
  git(root, "clone", "-q", "--bare", src.dir, bare);
  git(bare, "update-server-info");
  const want = `Basic ${Buffer.from(`x-access-token:${token}`).toString("base64")}`;
  let authed = 0;
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      if (req.headers.get("authorization") !== want) return new Response("auth", { status: 401, headers: { "www-authenticate": 'Basic realm="git"' } });
      authed++;
      const f = Bun.file(join(root, "http", decodeURIComponent(new URL(req.url).pathname)));
      return (await f.exists()) ? new Response(f) : new Response("not found", { status: 404 });
    },
  });
  return { url: `http://127.0.0.1:${server.port}/acme/widgets.git`, stop: () => server.stop(true), authed: () => authed };
}

test("a token is used through the credential helper and never written to disk", async () => {
  const token = "s3cr3t-token-value";
  const http = serveWithAuth(token);
  try {
    const home = mkdtempSync(join(root, "home-"));
    await expect(ensureRepo({ url: http.url }, home)).rejects.toThrow(/clone failed/);
    expect(http.authed()).toBe(0);

    const r = await ensureRepo({ url: http.url, token }, home);
    expect(http.authed()).toBeGreaterThan(0);
    expect(readFileSync(join(r.cwd, "main.txt"), "utf8")).toBe("on main\n");
    const config = readFileSync(join(r.cwd, ".git", "config"), "utf8");
    expect(config).not.toContain(token);
    expect(config).toContain("GIT_TOKEN"); // the helper that reads the session's env

    // Inside a session, GIT_TOKEN in the environment is enough for git to reach the remote.
    // (GIT_CONFIG_NOSYSTEM: a Cloud machine has no desktop keychain helper ahead of ours.)
    const base = { PATH: process.env.PATH!, HOME: home, GIT_TERMINAL_PROMPT: "0", GIT_CONFIG_NOSYSTEM: "1" };
    const fetchAs = (env: Record<string, string>) =>
      Bun.spawn(["git", "fetch", "origin"], { cwd: r.cwd, env: { ...base, ...env }, stdin: "ignore", stdout: "ignore", stderr: "ignore" }).exited;
    expect(await fetchAs({})).not.toBe(0);
    expect(await fetchAs({ GIT_TOKEN: token })).toBe(0);

    // A wrong token fails, and the message does not carry it.
    const e = await ensureRepo({ url: http.url, token: "wrong-token-value", dir: "elsewhere" }, home).catch((x: Error) => x);
    expect(e).toBeInstanceOf(Error);
    expect((e as Error).message).not.toContain("wrong-token-value");

    // Through the control plane: a per-request token, then a registered provider.
    const t = await startThread(app, { repo: { url: http.url }, gitToken: token });
    expect(errorOf(app, t.id)).toBe("");
    expect(JSON.stringify(app.control.getThread(t.id))).not.toContain(token);
    expect(JSON.stringify(app.store.events(t.id))).not.toContain(token);
    const denied = await startThread(app, { repo: { url: http.url } });
    expect(denied.status).toBe("error");
    gitCredentialProviders.push(({ url }) => (url === http.url ? { token } : null));
    const viaProvider = await startThread(app, { repo: { url: http.url } });
    expect(errorOf(app, viaProvider.id)).toBe("");
    gitCredentialProviders.pop();
  } finally {
    http.stop();
  }
});

test("update fast-forwards a reused checkout; a second repo with the same owner/name gets its own folder", async () => {
  const home = mkdtempSync(join(root, "home-"));
  const up = makeRepo(join(root, "up"), "acme", "moving");
  const a = await ensureRepo({ url: up.url }, home);
  const next = up.commit("next.txt", "next\n");
  const same = await ensureRepo({ url: up.url }, home);
  expect(same).toMatchObject({ reused: true, head: a.head, cwd: a.cwd });
  const b = await ensureRepo({ url: up.url, update: true }, home);
  expect(b).toMatchObject({ reused: true, head: next, branch: "main" });
  // Two callers at once: one clone, both get it.
  const twin = makeRepo(join(root, "twin"), "acme", "moving");
  const [x, y] = await Promise.all([ensureRepo({ url: twin.url }, home), ensureRepo({ url: twin.url }, home)]);
  expect(x.cwd).toBe(y.cwd);
  expect(x.cwd).not.toBe(a.cwd);
  expect([x.reused, y.reused].sort()).toEqual([false, true]);
  // When the remote is gone, an update keeps what is there and says so.
  rmSync(up.dir, { recursive: true, force: true });
  const kept = await ensureRepo({ url: up.url, update: true }, home);
  expect(kept.head).toBe(next);
  expect(kept.warning).toContain("fetch failed");
  await expect(ensureRepo({ url: up.url, dir: "../outside" }, home)).rejects.toThrow(/inside the home/);
});

test("shallow mode clones one commit, also for a branch that is not the default", async () => {
  const home = mkdtempSync(join(root, "home-"));
  const r = await ensureRepo({ url: src.url, mode: "shallow", ref: "feature", dir: "shallow" }, home);
  expect(r.branch).toBe("feature");
  expect(git(r.cwd, "rev-list", "--count", "HEAD")).toBe("1");
  expect(readFileSync(join(r.cwd, "feature.txt"), "utf8")).toBe("on feature\n");
});

test("only one thread type owns a request: an unknown environment is an error, not a plain clone", async () => {
  const t: ThreadInfo = await startThread(app, { environmentId: "env_missing", repo: { url: src.url } });
  expect(t.status).toBe("error");
  expect(errorOf(app, t.id)).toContain("no environment env_missing");
});
