import { afterAll, expect, test } from "bun:test";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import type { MachineFolderProjectRequest, ProjectionFetch } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_NS } from "@cloud-ts/protocol/ext/folder";
import type { P9Node, P9Tree } from "../apps/machine/src/ext/projection-9p.ts";
import { serveNfs4 } from "../apps/machine/src/ext/projection-nfs4.ts";
import {
  type Fetcher,
  FRESH_MS,
  PROJECTED_GIT_CONFIG,
  ProjectedTree,
  eagerFile,
  projectFolder,
  unprojectAll,
} from "../apps/machine/src/ext/projection.ts";
import type { MachineApi } from "../apps/machine/src/ext/types.ts";
import { ProjectionError, ProjectionSource } from "../packages/client/src/projection.ts";
import { foldersFeature } from "../server/control/src/features/folders.ts";
import type { FeatureCtx, LiveClient } from "../server/control/src/features/types.ts";
import { BunSql } from "../server/control/src/sql.ts";
import { git, tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// Regression & benchmark tests for large multi-worktree projected folder walks (`find .`) and startup latency (`before_folders_ms`).

const dir = tempReal("cloud-ts-projection-perf-");
afterAll(async () => {
  await unprojectAll();
  removeDir(dir);
});

test("eagerFile only preloads standard git metadata subdirs, never arbitrary directories parked inside .git", () => {
  expect(eagerFile([".git"], "HEAD", 21)).toBe(true);
  expect(eagerFile([".git", "refs", "remotes", "origin"], "main", 41)).toBe(true);
  expect(eagerFile([".git", "info"], "exclude", 120)).toBe(true);
  expect(eagerFile(["wt1", ".git", "worktrees", "w"], "HEAD", 41)).toBe(true);
  expect(eagerFile([".git", "modules", "sub", "refs", "heads"], "main", 41)).toBe(true);
  expect(eagerFile([".git", "modules", "sub", "objects", "pack"], "p.idx", 100)).toBe(false);
  expect(eagerFile([".git", "review-55616", "web", "services"], "idlePause.ts", 2000)).toBe(false);
  expect(eagerFile(["wt1", ".git", "cmux-guardrails"], "rule.json", 500)).toBe(false);
  expect(eagerFile([".git", "objects", "00"], "abcd", 200)).toBe(false);
  expect(eagerFile([".git", "logs", "refs", "remotes", "origin"], "main", 200)).toBe(false);
});

test("deep walk over a multi-worktree parent folder skips eager bulk storms, keeps ready hits past nodeCap eviction, and pipelines next chunks", async () => {
  const hq = join(dir, "hq");
  const mainRepo = join(hq, "repo-main");
  mkdirSync(join(mainRepo, "src", "pkg"), { recursive: true });
  mkdirSync(join(mainRepo, "dist", "assets"), { recursive: true });
  git(mainRepo, "init", "-q", "-b", "main");
  for (let i = 0; i < 20; i++) writeFileSync(join(mainRepo, "src", "pkg", `f${i}.ts`), `export const x${i} = ${i};\n`);
  writeFileSync(join(mainRepo, ".gitignore"), "dist/\n");
  writeFileSync(join(mainRepo, "CLAUDE.md"), "# repo\n");
  git(mainRepo, "add", "-A");
  git(mainRepo, "commit", "-qm", "init");

  // Populate shared .git with loose refs and an arbitrary non-metadata tree (like review checkouts parked in .git).
  mkdirSync(join(mainRepo, ".git", "refs", "remotes", "origin"), { recursive: true });
  for (let i = 0; i < 80; i++) writeFileSync(join(mainRepo, ".git", "refs", "remotes", "origin", `br-${i}`), `${String(i).padStart(40, "0")}\n`);
  mkdirSync(join(mainRepo, ".git", "review-extra", "nested"), { recursive: true });
  for (let i = 0; i < 60; i++) writeFileSync(join(mainRepo, ".git", "review-extra", "nested", `r${i}.ts`), "x".repeat(512));

  // Create 10 linked worktrees sharing mainRepo/.git, each with dist + node_modules + tracked .pem fixtures.
  for (let w = 0; w < 10; w++) {
    const wt = join(hq, `wt-${w}`);
    git(mainRepo, "worktree", "add", "-q", "-b", `b-${w}`, wt);
    mkdirSync(join(wt, "dist", "chunks"), { recursive: true });
    mkdirSync(join(wt, "node_modules", "dep", "lib"), { recursive: true });
    for (let i = 0; i < 15; i++) {
      writeFileSync(join(wt, "dist", "chunks", `c${i}.js`), `// ${i}\n`);
      writeFileSync(join(wt, "node_modules", "dep", "lib", `m${i}.js`), `// ${i}\n`);
    }
  }

  const src = new ProjectionSource(hq);
  const asked: ProjectionFetch[] = [];
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    // Simulate a small WAN RTT so pipelining and ready-hit gains are exercised.
    await Bun.sleep(10);
    try {
      if (ask.op === "list") {
        // Small listing budget + tight nodeCap below forces many chunks AND forgotAhead evictions.
        return Response.json(await src.list(ask.path, 350, ask.forgot, ask.walk));
      }
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    } catch (e) {
      return Response.json({ code: e instanceof ProjectionError ? e.code : "EIO" }, { status: 404 });
    }
  };

  // Tight nodeCap (1000) forces `forget()` and non-empty `forgot` arrays throughout the walk.
  const tree = new ProjectedTree(src.projection(), fetcher, join(dir, "cache", "multi-wt"), 1000);
  const t0 = performance.now();
  await tree.children(tree.root);
  // Wait for any initial root eager bulks to settle before starting the deep walk.
  await tree.settled();
  const bulksBeforeWalk = asked.filter((a) => a.op === "bulk").length;

  let dirs = 0;
  let files = 0;
  const walk = async (d: P9Node, depth: number) => {
    tree.opened(d);
    const kids = await tree.children(d);
    dirs++;
    for (const k of kids.values()) {
      if (k.t === "d") {
        tree.known(k);
        await walk(k, depth + 1);
      } else if (depth >= 1) {
        files++;
      }
    }
  };
  await walk(tree.root, 0);
  const elapsedMs = Math.round(performance.now() - t0);

  const listAsks = asked.filter((a) => a.op === "list");
  const bulksDuringWalk = asked.filter((a) => a.op === "bulk").length - bulksBeforeWalk;
  const forgotAsks = listAsks.filter((a) => a.op === "list" && a.forgot && a.forgot.length > 0).length;

  expect(dirs).toBeGreaterThan(150);
  expect(files).toBeGreaterThan(2000);
  // Deep walk must not trigger eager bulk storms for files nobody read.
  expect(bulksDuringWalk).toBe(0);
  // Eviction happened, yet `ready` prefetches stayed valid across non-empty `forgot` lists.
  expect(tree.stats.forgotten).toBeGreaterThan(20);
  expect(src.stats.ready).toBeGreaterThan(5);
  // Total list RPCs must be a small fraction of directories visited (batched + pipelined, never 1-per-dir).
  expect(listAsks.length).toBeLessThan(dirs / 5);

  // Explicitly verify that a non-empty `forgot` list (unopened dirs evicted at `nodeCap`) preserves a matching `ready` prefetch in `deep` walks.
  const src2 = new ProjectionSource(hq);
  // From the first worktree in the folder's own order: a walk that starts at the last one has nothing after it.
  const wts = (await src2.list("", 20)).dirs[""]!.map((e) => e.n).filter((n) => n.startsWith("wt-"));
  const first = await src2.list(wts[0]!, 120, [], "deep");
  expect(typeof first.next).toBe("string");
  const readyBefore = src2.stats.ready;
  const second = await src2.list(first.next!, 120, [`${wts.at(-1)}/dist/chunks`], "deep");
  expect(src2.stats.ready).toBe(readyBefore + 1);
  expect(second.dirs[first.next!]).toBeDefined();

  console.log(
    `multi-worktree walk benchmark: ${dirs} dirs, ${files} files in ${elapsedMs} ms, ` +
      `${listAsks.length} list RPCs (${src.stats.ready} ready hits, ${forgotAsks} with forgot), ${bulksDuringWalk} bulk RPCs during walk`,
  );
}, 30_000);

test("projectFolder returns after mounts while root listing warms in the background", async () => {
  const home = join(dir, "proj-home");
  const api = { home, chatsDir: join(home, "chats") } as MachineApi;
  const req = (id: string, sid: string): MachineFolderProjectRequest => ({
    sessionId: sid,
    id,
    projection: { v: 1, name: "proj", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } },
  });

  const events: string[] = [];
  const cmds: string[][] = [];
  const res = await projectFolder(
    req("fd_overlap0001", "s_overlap"),
    api,
    async () => {
      events.push("fetch:start");
      await Bun.sleep(80);
      events.push("fetch:done");
      return Response.json({ dirs: { "": [] } });
    },
    {
      platform: "linux",
      filesystems: async () => "nodev\tnfs4\n",
      execRoot: async (cmd) => {
        cmds.push(cmd);
        if (cmd[0] === "mount" && cmd.includes("nfs4")) events.push("mount:nfs4");
        if (cmd[0] === "mount" && cmd.includes("overlay")) events.push("mount:overlay");
        if (cmd[0] === "sh") events.push("git:config");
        return { code: 0, out: "" };
      },
    },
  );
  expect(res.cwd).toContain("proj");
  // Mounts started while the root listing was still in flight, and the response did not wait for the listing.
  expect(events).toContain("mount:nfs4");
  expect(events).not.toContain("fetch:done");
  await Bun.sleep(100);
  expect(events).toContain("fetch:done");
  // All PROJECTED_GIT_CONFIG settings went in a single privileged shell invocation instead of 5 serial spawns.
  const gitCmds = cmds.filter((c) => c[0] === "sh" && c[2]?.includes("git config --system"));
  expect(gitCmds).toHaveLength(1);
  for (const [k, v] of PROJECTED_GIT_CONFIG) expect(gitCmds[0]![2]).toContain(`git config --system ${k} ${v}`);

  // A failed background listing does not undo a usable mount or hold the session start.
  const failCmds: string[][] = [];
  const failedListing = await projectFolder(
    req("fd_failclean01", "s_fail"),
    api,
    async () => {
      await Bun.sleep(40);
      return Response.json({ error: "not connected", code: "EIO" }, { status: 503 });
    },
    {
      platform: "linux",
      filesystems: async () => "nodev\tnfs4\n",
      execRoot: async (cmd) => {
        failCmds.push(cmd);
        return { code: 0, out: "" };
      },
    },
  );
  expect(failedListing.cwd).toContain("proj");
  expect(failCmds.some((cmd) => cmd[0] === "mount" && cmd.includes("overlay"))).toBe(true);
  await Bun.sleep(60);
  const umounts = failCmds.filter((c) => c[0] === "umount" && c[1] === "-l").map((c) => c[2]);
  expect(umounts).toHaveLength(0);
});

test("foldersFeature binds inline FolderStart.projection without waiting for POST /v1/folders/:id and wakes relay immediately on early serve", async () => {
  const sql = new BunSql(join(dir, "folders-inline.sqlite"));
  const feature = foldersFeature({ fetchMs: 2000 });
  const sentToClient: unknown[] = [];
  const appended: unknown[] = [];
  const fakeClient = {
    principal: { userId: "u_1" },
    send: (msg: unknown) => sentToClient.push(msg),
  } as unknown as LiveClient;
  const ctx = {
    sql,
    control: {
      append: (_tid: string, ev: unknown) => appended.push(ev),
      machineToken: (id: string) => (id === "m_1" ? "tok_m1" : undefined),
    },
    requestMachine: async (_mid: string, _ns: string, _type: string, body: unknown) => {
      expect((body as MachineFolderProjectRequest).projection.name).toBe("hq");
      return { cwd: "/home/cmux/hq", ms: 5, transport: "nfs4" };
    },
    sendToMachine: () => {},
  } as unknown as FeatureCtx;
  feature.init!(ctx);

  const id = "fd_inline00001";
  const projection = { v: 1 as const, name: "hq", root: { n: "", t: "d" as const, m: 0o755, s: 0, mt: 1 } };
  // Client registers `serve` BEFORE `createThread` arrives: must be kept for the same owner.
  feature.onClientExt!(fakeClient, { op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [id] } }, ctx);

  const t0 = performance.now();
  const started = await feature.beforeSessionStart!(
    {
      thread: { id: "t_1", sessionId: "s_1", createdBy: "u_1" } as never,
      machine: { id: "m_1" } as never,
      req: { prompt: "hi", agent: "claude", folder: { id, name: "hq", projected: true, projection } as never },
    },
    ctx,
  );
  // No wait for `POST /v1/folders/:id`.
  expect(performance.now() - t0).toBeLessThan(200);
  expect(started).toEqual({ cwd: "/home/cmux/hq" });

  // Backwards-compatible `POST /v1/folders/:id` arriving after inline start succeeds cleanly (200, not 409).
  const routes = feature.routes!(ctx);
  const postRoute = routes["POST /v1/folders/:id"] as (req: Request & { params: Record<string, string> }, rc: unknown) => Promise<Response>;
  const reqObj = Object.assign(new Request(`http://localhost/v1/folders/${id}`, { method: "POST", body: JSON.stringify({ projection }) }), {
    params: { id },
  });
  const postRes = await postRoute(reqObj, { principal: { userId: "u_1" }, url: new URL(`http://localhost/v1/folders/${id}`) });
  expect(postRes.status).toBe(200);

  // Machine fetch hits the early-registered socket immediately with zero 50 ms polling delay.
  const fetchRoute = (routes["POST /v1/folders/machine/:id/fetch"] as { handler: (req: Request & { params: Record<string, string> }, rc: unknown) => Promise<Response> }).handler;
  const answerRoute = routes["POST /v1/folders/:id/answers/:req"] as (req: Request & { params: Record<string, string> }, rc: unknown) => Promise<Response>;
  const fetchReq = Object.assign(new Request(`http://localhost/v1/folders/machine/${id}/fetch?machine=m_1&token=tok_m1`, { method: "POST", body: JSON.stringify({ op: "list", path: "" }) }), {
    params: { id },
  });
  const fetchPromise = fetchRoute(fetchReq, { url: new URL(`http://localhost/v1/folders/machine/${id}/fetch?machine=m_1&token=tok_m1`) });
  await Bun.sleep(5);
  expect(sentToClient).toHaveLength(1);
  const reqId = ((sentToClient[0] as { body: { req: string } }).body).req;
  const ansReq = Object.assign(new Request(`http://localhost/v1/folders/${id}/answers/${reqId}`, { method: "POST", body: JSON.stringify({ dirs: { "": [] } }) }), {
    params: { id, req: reqId },
  });
  await answerRoute(ansReq, { principal: { userId: "u_1" }, url: new URL(`http://localhost/v1/folders/${id}/answers/${reqId}`) });
  const relayed = await fetchPromise;
  expect(relayed.status).toBe(200);
  expect(await relayed.json()).toEqual({ dirs: { "": [] } });
  sql.db.close();
});

test("foldersFeature pins the active projection server across periodic serve heartbeats and secondary tabs, ignores secondary changed wakes, and fails over on timeout or close", async () => {
  const sql = new BunSql(join(dir, "folders-pin.sqlite"));
  const feature = foldersFeature({ fetchMs: 120 });
  const sentA: { body: { req: string; op: string } }[] = [];
  const sentB: { body: { req: string; op: string } }[] = [];
  const machineExt: unknown[] = [];
  const clientA = { principal: { userId: "u_1" }, send: (msg: unknown) => sentA.push(msg as (typeof sentA)[number]) } as unknown as LiveClient;
  const clientB = { principal: { userId: "u_1" }, send: (msg: unknown) => sentB.push(msg as (typeof sentB)[number]) } as unknown as LiveClient;
  const ctx = {
    sql,
    control: {
      append: () => {},
      machineToken: (id: string) => (id === "m_1" ? "tok_m1" : undefined),
    },
    requestMachine: async () => ({ cwd: "/home/cmux/hq", ms: 5, transport: "nfs4" }),
    sendToMachine: (_mid: string, msg: unknown) => machineExt.push(msg),
  } as unknown as FeatureCtx;
  feature.init!(ctx);

  const id = "fd_pinserver01";
  const projection = { v: 1 as const, name: "hq", root: { n: "", t: "d" as const, m: 0o755, s: 0, mt: 1 } };
  feature.onClientExt!(clientA, { op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [id] } }, ctx);
  await feature.beforeSessionStart!(
    {
      thread: { id: "t_1", sessionId: "s_1", createdBy: "u_1" } as never,
      machine: { id: "m_1" } as never,
      req: { prompt: "hi", agent: "claude", folder: { id, name: "hq", projected: true, projection } as never },
    },
    ctx,
  );

  // Secondary tab registers `serve` and both tabs send periodic 5s `serve` heartbeats: active server stays pinned to clientA.
  feature.onClientExt!(clientB, { op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [id] } }, ctx);
  feature.onClientExt!(clientA, { op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [id] } }, ctx);
  feature.onClientExt!(clientB, { op: "ext", ns: FOLDER_NS, type: "serve", body: { ids: [id] } }, ctx);

  // Secondary tab's startup `changed` wake is ignored while clientA is pinned; clientA's own `changed` IS forwarded.
  feature.onClientExt!(clientB, { op: "ext", ns: FOLDER_NS, type: "changed", body: { ids: [id] } }, ctx);
  expect(machineExt).toHaveLength(0);
  feature.onClientExt!(clientA, { op: "ext", ns: FOLDER_NS, type: "changed", body: { ids: [id] } }, ctx);
  expect(machineExt).toHaveLength(1);

  const routes = feature.routes!(ctx);
  const fetchRoute = (routes["POST /v1/folders/machine/:id/fetch"] as { handler: (req: Request & { params: Record<string, string> }, rc: unknown) => Promise<Response> }).handler;
  const answerRoute = routes["POST /v1/folders/:id/answers/:req"] as (req: Request & { params: Record<string, string> }, rc: unknown) => Promise<Response>;
  const askMachine = (body: unknown) => {
    const req = Object.assign(new Request(`http://localhost/v1/folders/machine/${id}/fetch?machine=m_1&token=tok_m1`, { method: "POST", body: JSON.stringify(body) }), { params: { id } });
    return fetchRoute(req, { url: new URL(`http://localhost/v1/folders/machine/${id}/fetch?machine=m_1&token=tok_m1`) });
  };
  const answer = (reqId: string, body: unknown) => {
    const req = Object.assign(new Request(`http://localhost/v1/folders/${id}/answers/${reqId}`, { method: "POST", body: JSON.stringify(body) }), { params: { id, req: reqId } });
    return answerRoute(req, { principal: { userId: "u_1" }, url: new URL(`http://localhost/v1/folders/${id}/answers/${reqId}`) });
  };

  // Fetch 1 & 2 both go to pinned clientA, never ping-ponging to clientB.
  for (let i = 0; i < 2; i++) {
    const p = askMachine({ op: "changes", since: "eA:1" });
    await Bun.sleep(5);
    expect(sentA).toHaveLength(i + 1);
    expect(sentB).toHaveLength(0);
    await answer(sentA[i]!.body.req, { at: `eA:${i + 2}`, dirs: [] });
    expect((await p).status).toBe(200);
  }

  // If pinned clientA stalls and times out (504), it is demoted so the next request fails over to clientB.
  const timedOut = await askMachine({ op: "changes", since: "eA:3" });
  expect(timedOut.status).toBe(504);
  expect(sentA).toHaveLength(3);
  expect(sentB).toHaveLength(0);

  const failOver = askMachine({ op: "changes", since: "eA:3" });
  await Bun.sleep(5);
  expect(sentB).toHaveLength(1);
  await answer(sentB[0]!.body.req, { at: "eB:1", all: true });
  expect((await failOver).status).toBe(200);

  // When clientB disconnects, traffic cleanly fails back to clientA.
  feature.onClientClose!(clientB, ctx);
  const backToA = askMachine({ op: "changes", since: "eB:1" });
  await Bun.sleep(5);
  expect(sentA).toHaveLength(4);
  await answer(sentA[3]!.body.req, { at: "eA:4", all: true });
  expect((await backToA).status).toBe(200);
  sql.db.close();
});

test("ProjectedTree batches relists after { all: true } instead of serial listOnly, preserves inodes, and keeps only:true for single-dir edits", async () => {
  const root = join(dir, "batched-relist");
  for (let i = 0; i < 30; i++) {
    mkdirSync(join(root, `g${i}`, "sub"), { recursive: true });
    for (let k = 0; k < 10; k++) writeFileSync(join(root, `g${i}`, "sub", `f${k}.txt`), `v1-${i}-${k}\n`);
  }
  const src1 = new ProjectionSource(root);
  const src2 = new ProjectionSource(root); // simulates a second bridge / restarted server with a fresh epoch
  try {
  let activeSrc = src1;
  const asked: ProjectionFetch[] = [];
  let onListFetch: (() => Promise<void> | void) | null = null;
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    try {
      const a = ask.op === "list" && !ask.only ? { json: await activeSrc.list(ask.path, 200, ask.forgot, ask.walk) } : await activeSrc.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    } catch (e) {
      return Response.json({ code: e instanceof ProjectionError ? e.code : "EIO" }, { status: 404 });
    }
  };

  const tree = new ProjectedTree(src1.projection(), fetcher, join(dir, "cache", "batched-relist"));
  // Walk the entire 61-directory tree initially so every directory is held in memory.
  const walkAll = async () => {
    let dirs = 0;
    let files = 0;
    const visit = async (d: P9Node) => {
      tree.opened(d);
      const kids = await tree.children(d);
      dirs++;
      for (const k of kids.values()) {
        if (k.t === "d") await visit(k);
        else files++;
      }
    };
    await visit(tree.root);
    return { dirs, files };
  };
  const firstWalk = await walkAll();
  expect(firstWalk).toEqual({ dirs: 61, files: 300 });
  const g0Sub = (await tree.children((await tree.children(tree.root)).get("g0")!)).get("sub")!;
  const f0 = (await tree.children(g0Sub)).get("f0.txt")!;
  const f1 = (await tree.children(g0Sub)).get("f1.txt")!;
  expect(new TextDecoder().decode(await tree.read(f0, 0, 100))).toBe("v1-0-0\n");

  // Modify f0, delete f1, and add f_new on disk, then switch to src2 so `changes` returns `{ all: true }`.
  writeFileSync(join(root, "g0", "sub", "f0.txt"), "v2-updated-content\n");
  rmSync(join(root, "g0", "sub", "f1.txt"));
  writeFileSync(join(root, "g0", "sub", "f_new.txt"), "brand-new\n");
  activeSrc = src2;
  await tree.askNow();

  const beforeRelistWalk = asked.length;
  const secondWalk = await walkAll();
  expect(secondWalk).toEqual({ dirs: 61, files: 300 });

  const relistAsks = asked.slice(beforeRelistWalk).filter((a) => a.op === "list");
  // Zero serial `only: true` RPCs during bulk post-`{ all: true }` refresh, and far fewer RPCs than the 61 directories.
  expect(relistAsks.filter((a) => a.op === "list" && a.only === true)).toHaveLength(0);
  expect(relistAsks.length).toBeLessThan(12);

  // Existing inode survived, updated file dropped old cached bytes, new file appeared, deleted file is gone.
  const refreshedKids = await tree.children(g0Sub);
  expect(refreshedKids.get("f0.txt")).toBe(f0);
  expect(new TextDecoder().decode(await tree.read(f0, 0, 100))).toBe("v2-updated-content\n");
  expect(refreshedKids.has("f_new.txt")).toBe(true);
  expect(refreshedKids.has("f1.txt")).toBe(false);
  expect(f1.gone).toBe(true);

  // Concurrent invalidation safety: if a child directory is marked stale AGAIN while a batched relist is in flight,
  // it stays stale and picks up the newer edit on its next read.
  let pollMode: "all" | "single" | "none" = "none";
  let singleDir = "";
  const tree2 = new ProjectedTree(
    src2.projection(),
    async (ask) => {
      if (ask.op === "changes") {
        if (pollMode === "all") {
          pollMode = "none";
          return Response.json({ at: "e:2", all: true });
        }
        if (pollMode === "single") {
          pollMode = "none";
          return Response.json({ at: "e:3", dirs: [singleDir] });
        }
        return Response.json({ at: "e:4", dirs: [] });
      }
      const a = ask.op === "list" && !ask.only ? { json: await src2.list(ask.path, 500, ask.forgot, ask.walk) } : await src2.answer(ask);
      if (ask.op === "list" && onListFetch) {
        const hook = onListFetch;
        onListFetch = null;
        await hook();
      }
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    },
    join(dir, "cache", "batched-relist-race"),
  );
  const top2 = await tree2.children(tree2.root);
  const g1 = top2.get("g1")!;
  const g1Sub = (await tree2.children(g1)).get("sub")!;
  await tree2.children(g1Sub);

  // Trigger `{ all: true }`; while `relist(root)` is in flight, write a newer file in `g1/sub` and deliver a targeted mark.
  pollMode = "all";
  await tree2.askNow();
  onListFetch = async () => {
    writeFileSync(join(root, "g1", "sub", "race.txt"), "during-relist\n");
    pollMode = "single";
    singleDir = "g1/sub";
    await tree2.askNow();
  };
  await tree2.children(tree2.root);
  // `g1/sub` was marked at a newer generation than the in-flight batched relist, so reading it now fetches `race.txt`.
  expect((await tree2.children(g1Sub)).has("race.txt")).toBe(true);

  // After bulk staleness clears, a single-directory change still uses targeted `{ only: true }`.
  const targetedAsks: ProjectionFetch[] = [];
  const tree3 = new ProjectedTree(
    src2.projection(),
    async (ask) => {
      targetedAsks.push(ask);
      if (ask.op === "changes") return Response.json({ at: "e:10", dirs: ["g2/sub"] });
      const a = await src2.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    },
    join(dir, "cache", "single-only"),
  );
  const g2Sub = (await tree3.children((await tree3.children(tree3.root)).get("g2")!)).get("sub")!;
  await tree3.children(g2Sub);
  await tree3.askNow();
  const beforeSingle = targetedAsks.length;
  await tree3.children(g2Sub);
  expect(targetedAsks.slice(beforeSingle)).toEqual([{ op: "list", path: "g2/sub", only: true }]);
  } finally {
    src1.stopWatching();
    src2.stopWatching();
  }
});

test("ProjectedTree.fresh() never blocks steady active calls even while a slow changes poll is in flight", async () => {
  let releasePoll!: () => void;
  let pollCount = 0;
  const tree = new ProjectedTree(
    { v: 1, name: "w", root: { n: "", t: "d", m: 0o755, s: 0, mt: 1 } },
    async (ask) => {
      if (ask.op === "changes") {
        pollCount++;
        if (pollCount === 1) return Response.json({ at: "e:1", dirs: [] });
        await new Promise<void>((r) => (releasePoll = r));
        return Response.json({ at: "e:2", dirs: [] });
      }
      return Response.json({ dirs: { "": [] } });
    },
    join(dir, "cache", "fresh-active"),
  );
  // First poll establishes baseline.
  await tree.fresh();
  expect(pollCount).toBe(1);
  // Simulate steady active use across FRESH_MS (every 200ms) while poll #2 hangs: must NEVER return a blocking promise.
  for (let i = 0; i < 7; i++) {
    await Bun.sleep(200);
    const wait = tree.fresh();
    expect(wait).toBeUndefined();
  }
  expect(pollCount).toBe(2);
  releasePoll();
});

test("serveNfs4 reports numlinks=1 for directories and paginates large directories accurately via indexed cache", async () => {
  type N = P9Node & { kids?: Map<string, N> };
  const root: N = { ino: 1, t: "d", mode: 0o755, size: 0, mtime: 1_700_000_000, mtimeNs: 0, name: "", parent: null, kids: new Map() };
  const bigDir: N = { ino: 2, t: "d", mode: 0o755, size: 0, mtime: 1_700_000_000, mtimeNs: 0, name: "big", parent: root, kids: new Map() };
  root.kids!.set("big", bigDir);
  for (let i = 0; i < 400; i++) {
    const name = `entry-${String(i).padStart(4, "0")}.txt`;
    bigDir.kids!.set(name, { ino: 10 + i, t: "f", mode: 0o644, size: 1, mtime: 1_700_000_000, mtimeNs: 0, name, parent: bigDir });
  }
  const tree: P9Tree = { root, children: async (d) => (d as N).kids!, read: async () => new Uint8Array(0) };
  const server = serveNfs4(tree, { uid: 1000, gid: 1000 }, { anyPort: true });
  const sock = connect(server.port, "127.0.0.1");
  let inbox = Buffer.alloc(0);
  const pending = new Map<number, (b: Buffer) => void>();
  let xid = 1;
  sock.on("data", (d) => {
    inbox = Buffer.concat([inbox, d as Buffer]);
    while (inbox.length >= 4) {
      const sz = inbox.readUInt32BE(0) & 0x7fffffff;
      if (inbox.length < 4 + sz) break;
      const msg = inbox.subarray(4, 4 + sz);
      inbox = inbox.subarray(4 + sz);
      pending.get(msg.readUInt32BE(0))?.(Buffer.from(msg));
    }
  });
  const u32 = (x: number) => {
    const b = Buffer.alloc(4);
    b.writeUInt32BE(x >>> 0);
    return b;
  };
  const u64 = (x: number) => Buffer.concat([u32(Math.floor(x / 2 ** 32)), u32(x)]);
  const opq = (d: Uint8Array | string) => {
    const b = typeof d === "string" ? Buffer.from(d) : Buffer.from(d);
    return Buffer.concat([u32(b.length), b, Buffer.alloc((4 - (b.length % 4)) % 4)]);
  };
  const compound = (ops: Buffer[]) => {
    const id = xid++;
    const body = Buffer.concat([opq("t"), u32(0), u32(ops.length), ...ops]);
    const msg = Buffer.concat([u32(id), u32(0), u32(2), u32(100003), u32(4), u32(1), u32(1), opq(Buffer.concat([u32(0), opq("m"), u32(0), u32(0), u32(0)])), u32(0), u32(0), body]);
    sock.write(Buffer.concat([u32((0x80000000 | msg.length) >>> 0), msg]));
    return new Promise<Buffer>((res) => pending.set(id, res));
  };
  try {
    // Check numlinks (attr 35 => word 1 bit 3) on root directory is 1.
    const ga = await compound([u32(24), Buffer.concat([u32(9), u32(2), u32(0), u32(1 << 3)])]);
    // Skip RPC header (24), status (4), tag "t" (8), count (4), PUTROOTFH [op,st] (8), GETATTR [op,st] (8), bitmap [2,0,8] (12), attrlen (4)
    const numlinks = ga.readUInt32BE(24 + 4 + 8 + 4 + 8 + 8 + 12 + 4);
    expect(numlinks).toBe(1);

    // Get handle of `big` and paginate READDIR with small maxcount (4096) requesting type+fileid.
    const lh = await compound([u32(24), Buffer.concat([u32(15), opq("big")]), u32(10)]);
    const fhOff = 24 + 4 + 8 + 4 + 8 * 3;
    const fhLen = lh.readUInt32BE(fhOff);
    const fh = lh.subarray(fhOff + 4, fhOff + 4 + fhLen);

    const names: string[] = [];
    let cookie = 0;
    let pages = 0;
    for (let eof = false; !eof; pages++) {
      const r = await compound([
        Buffer.concat([u32(22), opq(fh)]),
        Buffer.concat([u32(26), u64(cookie), Buffer.alloc(8), u32(2048), u32(4096), u32(1), u32((1 << 1) | (1 << 20))]),
      ]);
      let o = 24 + 4 + 8 + 4 + 8 * 2 + 8; // past header, status, tag, count, 2 op headers, verifier
      while (r.readUInt32BE(o) === 1) {
        o += 4;
        cookie = r.readUInt32BE(o) * 2 ** 32 + r.readUInt32BE(o + 4);
        o += 8;
        const nlen = r.readUInt32BE(o);
        o += 4;
        names.push(r.subarray(o, o + nlen).toString("utf8"));
        o += (nlen + 3) & ~3;
        const bcnt = r.readUInt32BE(o);
        o += 4 + bcnt * 4;
        const alen = r.readUInt32BE(o);
        o += 4 + ((alen + 3) & ~3);
      }
      o += 4;
      eof = r.readUInt32BE(o) === 1;
    }
    expect(pages).toBeGreaterThan(3);
    expect(names).toEqual([...bigDir.kids!.keys()]);
  } finally {
    sock.destroy();
    server.stop();
  }
});
