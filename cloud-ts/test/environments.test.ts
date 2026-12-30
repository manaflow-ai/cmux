import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import type { FromControl } from "@cloud-ts/protocol";
import type { EnvironmentBuild, EnvironmentBuildResponse, EnvironmentInfo } from "@cloud-ts/protocol/ext/env";
import type { RepoCdResponse } from "@cloud-ts/protocol/ext/repo";
import { environments } from "../server/control/src/features/environments.ts";
import { repos } from "../server/control/src/features/repos.ts";
import { start } from "../server/control/src/main.ts";
import { type App, api, errorOf, git, makeRepo, startThread, texts, tmp, until } from "./repo-fixture.ts";

setDefaultTimeout(60_000);

let app: App;
const root = tmp("cloud-ts-envs-");
const dataDir = join(root, "data");
const src = makeRepo(join(root, "src"), "acme", "service");

// Stands in for a dependency install: it leaves a file in the repo, one in the home folder
// (appended, so a second run shows), and prints to stdout and stderr.
const SETUP = `echo "installing for $FLAVOR"
echo "deps for $FLAVOR" > deps.txt
echo run >> "$HOME/setup-runs"
echo "a warning" >&2`;

type EnvBody = { environment: EnvironmentInfo };
const getEnv = async (id: string) => (await api<EnvBody>(app, "GET", `/v1/environments/${id}`)).body.environment;
const ready = (id: string, buildId?: string) =>
  until(async () => {
    const e = await getEnv(id);
    return e.build && e.build.status !== "failed" && e.status === "ready" && (!buildId || e.build.id !== buildId) && e;
  });
const snapshots = () => (existsSync(join(dataDir, "machines", "_snapshots")) ? readdirSync(join(dataDir, "machines", "_snapshots")) : []);
const machineOf = (id: string | null) => app.control.getMachine(id!)!;
const homeOf = (cwd: string) => cwd.slice(0, cwd.indexOf(`${join("/", "repos", "acme")}`));

beforeAll(async () => {
  app = await start({
    port: 0,
    dataDir,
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

let envId = "";
let firstBuild = "";

test("creating an environment builds it: clone, setup with its env, snapshot; the log is kept", async () => {
  const ws = new WebSocket(`${app.url.replace("http", "ws")}/v1/live`);
  const notices: string[] = [];
  await new Promise<void>((res) => {
    ws.onopen = () => {
      ws.send(JSON.stringify({ op: "sub", threadId: "*" }));
      res();
    };
    ws.onmessage = (m) => {
      const msg = JSON.parse(m.data as string) as FromControl;
      if (msg.op === "ext" && msg.ns === "env" && msg.type === "build") notices.push((msg.body as { status: string }).status);
    };
  });

  const r = await api<EnvBody>(app, "POST", "/v1/environments", {
    name: "service",
    repo: { url: src.url },
    setup: SETUP,
    env: { FLAVOR: "vanilla" },
    gitToken: "tok-not-returned",
  });
  expect(r.status).toBe(200);
  envId = r.body.environment.id;
  expect(r.body.environment).toMatchObject({ name: "service", status: "building", envKeys: ["FLAVOR"], hasGitToken: true, snapshot: null });
  expect(r.body.environment.build).toMatchObject({ status: "queued", reason: "create" });
  // Values of env vars and the git token never come back, and are never stored in plaintext in SQLite.
  expect(JSON.stringify(r.body)).not.toContain("vanilla");
  expect(JSON.stringify(r.body)).not.toContain("tok-not-returned");
  const rawRow = app.sql.get<{ json: string }>("SELECT json FROM env_environments WHERE id = ?", envId)!.json;
  expect(rawRow).not.toContain("vanilla");
  expect(rawRow).not.toContain("tok-not-returned");

  const e = await ready(envId);
  firstBuild = e.build!.id;
  expect(e.build).toMatchObject({ status: "ready", error: null, head: src.git("rev-parse", "HEAD") });
  expect(e.snapshot).toMatchObject({ buildId: firstBuild, head: src.git("rev-parse", "HEAD") });
  expect(e.staleReason).toBeNull();
  expect(snapshots()).toHaveLength(1);

  const b = (await api<EnvironmentBuildResponse>(app, "GET", `/v1/environments/${envId}/builds/${firstBuild}`)).body;
  expect(b.log).toContain("[build] cloning acme/service");
  expect(b.log).toContain("installing for vanilla\n");
  expect(b.log).toContain("a warning\n");
  expect(b.log).toContain("[build] ready");
  expect(b.logOffset).toBe(b.log.length);
  const tail = (await api<EnvironmentBuildResponse>(app, "GET", `/v1/environments/${envId}/builds/${firstBuild}?since=${b.logOffset - 14}`)).body;
  expect(tail.log).toBe("[build] ready\n");
  const list = (await api<{ builds: EnvironmentBuild[] }>(app, "GET", `/v1/environments/${envId}/builds`)).body.builds;
  expect(list.map((x) => x.id)).toEqual([firstBuild]);

  // The build machine is gone, and live clients heard each step.
  await until(() => !app.control.listMachines().some((m) => m.name.startsWith("env-build-")));
  expect(notices).toEqual(["booting", "cloning", "setup", "snapshotting", "ready"]);
  ws.close();

  const all = (await api<{ environments: EnvironmentInfo[] }>(app, "GET", "/v1/environments")).body.environments;
  expect(all.map((x) => x.id)).toEqual([envId]);
});

test("a thread that names the environment boots from the snapshot: repo and deps are there, setup does not run again", async () => {
  const t = await startThread(app, { environmentId: envId });
  expect(errorOf(app, t.id)).toBe("");
  expect(texts(app, t.id)).toBe("ok");
  const m = machineOf(t.machineId);
  expect(m.environmentId).toBe(envId);
  expect(m.name.startsWith("env-service-")).toBe(true);
  expect(t.cwd!.endsWith(join("repos", "acme", "service"))).toBe(true);
  expect(readFileSync(join(t.cwd!, "deps.txt"), "utf8")).toBe("deps for vanilla\n");
  expect(readFileSync(join(homeOf(t.cwd!), "setup-runs"), "utf8")).toBe("run\n");
  expect(t.repo).toMatchObject({ owner: "acme", name: "service" });
  const card = app.store.events(t.id).filter((e) => e.ev.t === "tool");
  expect((card[0]!.ev as { detail?: string }).detail).toBe("from its snapshot");

  // By name too, and each thread gets its own machine from the snapshot.
  const u = await startThread(app, { environmentId: "service" });
  expect(errorOf(app, u.id)).toBe("");
  expect(u.machineId).not.toBe(t.machineId);
  expect(machineOf(u.machineId).environmentId).toBe(envId);
});

test("cd keeps the environment's env without leaking GIT_TOKEN into session env", async () => {
  const t = await startThread(app, { environmentId: envId });
  // The echo agent has no view of its env, so check what the control plane hands to a moved session.
  const other = makeRepo(join(root, "src"), "acme", "library");
  const sent: { env?: Record<string, string>; cwd?: string }[] = [];
  const real = app.control.ctx.sendToMachine;
  (app.control.ctx as { sendToMachine: typeof real }).sendToMachine = (id, m) => {
    if (m.op === "session.start") sent.push(m);
    return real(id, m);
  };
  try {
    const r = await api<RepoCdResponse>(app, "POST", `/v1/threads/${t.id}/repo`, { repo: { url: other.url } });
    expect(r.status).toBe(200);
    expect(sent).toHaveLength(1);
    expect(sent[0]!.cwd).toBe(r.body.checkout.cwd);
    expect(sent[0]!.env).toEqual({ FLAVOR: "vanilla" });
    expect(sent[0]!.env?.GIT_TOKEN).toBeUndefined();
  } finally {
    (app.control.ctx as { sendToMachine: typeof real }).sendToMachine = real;
  }
});

test("changing the definition makes the snapshot stale and rebuilds; threads use the old snapshot meanwhile", async () => {
  const head2 = src.commit("second.txt", "second\n");
  const r = await api<EnvBody>(app, "PATCH", `/v1/environments/${envId}`, { env: { FLAVOR: "mint" } });
  expect(r.body.environment).toMatchObject({ status: "stale", staleReason: "spec" });
  expect(r.body.environment.build).toMatchObject({ reason: "spec" });
  expect(r.body.environment.build!.id).not.toBe(firstBuild);

  // Started while the rebuild runs: boots from the stale snapshot, and fetches the repo first.
  const t = await startThread(app, { environmentId: envId });
  expect(errorOf(app, t.id)).toBe("");
  expect(machineOf(t.machineId).environmentId).toBe(envId);
  if (readFileSync(join(t.cwd!, "deps.txt"), "utf8") === "deps for vanilla\n") expect(git(t.cwd!, "rev-parse", "HEAD")).toBe(head2);

  const e = await ready(envId, firstBuild);
  expect(e.snapshot!.head).toBe(head2);
  expect(e.staleReason).toBeNull();
  // The old snapshot is replaced and deleted (the local driver deletes snapshots since the
  // machine lifecycle area added `deleteSnapshot`); the thread above booted from its own copy.
  await until(() => snapshots().length === 1);
  const u = await startThread(app, { environmentId: envId });
  expect(readFileSync(join(u.cwd!, "deps.txt"), "utf8")).toBe("deps for mint\n");
  expect(readFileSync(join(u.cwd!, "second.txt"), "utf8")).toBe("second\n");

  // A change that does not touch the snapshot's inputs does not rebuild.
  const same = await api<EnvBody>(app, "PATCH", `/v1/environments/${envId}`, { fetchOnStart: true, gitToken: null });
  expect(same.body.environment).toMatchObject({ status: "ready", fetchOnStart: true, hasGitToken: false });
  expect(same.body.environment.build!.id).toBe(e.build!.id);
});

test("fetchOnStart and a ref on the request bring newer commits into a thread from the snapshot", async () => {
  const head3 = src.commit("third.txt", "third\n");
  src.git("checkout", "-q", "-b", "side");
  const side = src.commit("side.txt", "side\n");
  src.git("checkout", "-q", "main");
  const t = await startThread(app, { environmentId: envId });
  expect(git(t.cwd!, "rev-parse", "HEAD")).toBe(head3);
  const u = await startThread(app, { environmentId: envId, repo: { ref: "side" } });
  expect(errorOf(app, u.id)).toBe("");
  expect(git(u.cwd!, "rev-parse", "HEAD")).toBe(side);
  expect(readFileSync(join(u.cwd!, "deps.txt"), "utf8")).toBe("deps for mint\n");
});

test("a thread whose snapshot is replaced while its machine boots fetches the repo", async () => {
  const repo = makeRepo(join(root, "src"), "acme", "swapped");
  const made = await api<EnvBody>(app, "POST", "/v1/environments", { name: "swapped", repo: { url: repo.url }, setup: SETUP, env: { FLAVOR: "vanilla" } });
  const id = made.body.environment.id;
  const first = (await ready(id)).build!.id;
  const newer = repo.commit("newer.txt", "newer\n");

  // The whole rebuild runs between the boot from the old snapshot and the start of the session.
  const control = app.control as { createMachine: typeof app.control.createMachine };
  const real = control.createMachine;
  let replaced = false;
  control.createMachine = async (o) => {
    const m = await real.call(app.control, o);
    if (o.snapshot && o.environmentId === id && !replaced) {
      replaced = true;
      await api(app, "PATCH", `/v1/environments/${id}`, { env: { FLAVOR: "mint" } });
      await ready(id, first);
    }
    return m;
  };
  try {
    const t = await startThread(app, { environmentId: id });
    expect(replaced).toBe(true);
    expect(errorOf(app, t.id)).toBe("");
    expect(readFileSync(join(t.cwd!, "deps.txt"), "utf8")).toBe("deps for vanilla\n"); // the old snapshot's machine
    expect(git(t.cwd!, "rev-parse", "HEAD")).toBe(newer);
  } finally {
    control.createMachine = real;
  }
  await api(app, "DELETE", `/v1/environments/${id}`);
});

test("an old snapshot is stale by age and rebuilt in the background on the next thread", async () => {
  const before = await getEnv(envId);
  await api(app, "PATCH", `/v1/environments/${envId}`, { maxAgeMs: 1, fetchOnStart: false });
  await Bun.sleep(5);
  expect(await getEnv(envId)).toMatchObject({ status: "stale", staleReason: "age" });
  const t = await startThread(app, { environmentId: envId });
  expect(errorOf(app, t.id)).toBe("");
  const during = await getEnv(envId);
  expect(during.build!.id).not.toBe(before.build!.id);
  expect(during.build!.reason).toBe("age");
  await until(async () => (await getEnv(envId)).build!.status === "ready");
  await api(app, "PATCH", `/v1/environments/${envId}`, { maxAgeMs: null });
  expect((await getEnv(envId)).status).toBe("ready");
});

test("spares: a machine kept booted from the snapshot is claimed by the next thread", async () => {
  await api(app, "PATCH", `/v1/environments/${envId}`, { spares: 1 });
  const spare = await until(() => app.control.listMachines().find((m) => m.name.startsWith("env-service-spare-") && m.state === "ready" && app.control.isLinked(m.id)));
  expect(spare.keep).toBe(true);
  const t = await startThread(app, { environmentId: envId });
  expect(t.machineId).toBe(spare.id);
  expect(t.marks.path).toBe("warm");
  expect(machineOf(t.machineId).keep).toBe(false);
  expect(readFileSync(join(t.cwd!, "deps.txt"), "utf8")).toBe("deps for mint\n");
  // The spare is replaced, and removed again when the count goes back to 0.
  const next = await until(() => app.control.listMachines().find((m) => m.name.startsWith("env-service-spare-") && m.id !== spare.id));
  await api(app, "PATCH", `/v1/environments/${envId}`, { spares: 0 });
  await until(() => !app.control.getMachine(next.id));
});

test("a snapshot that will not boot is dropped and rebuilt; the thread sets up on its own machine", async () => {
  for (const s of snapshots()) rmSync(join(dataDir, "machines", "_snapshots", s), { recursive: true, force: true });
  const before = (await getEnv(envId)).build!.id;
  const machines = app.control.listMachines().length;
  const t = await startThread(app, { environmentId: envId });
  expect(errorOf(app, t.id)).toBe("");
  expect(machineOf(t.machineId).environmentId ?? null).toBeNull();
  expect(readFileSync(join(t.cwd!, "deps.txt"), "utf8")).toBe("deps for mint\n");
  expect(readFileSync(join(homeOf(t.cwd!), "setup-runs"), "utf8")).toBe("run\n");
  const card = app.store.events(t.id).filter((e) => e.ev.t === "tool");
  expect((card[0]!.ev as { detail?: string }).detail).toBe("setting up on this machine");
  // No half-made machine record is left behind by the failed boot.
  expect(app.control.listMachines().filter((m) => m.state === "creating")).toEqual([]);
  expect(app.control.listMachines().length).toBeLessThanOrEqual(machines + 2);
  const e = await getEnv(envId);
  expect(e.build!.id).not.toBe(before);
  expect(e.build!.reason).toBe("lost");

  // A second thread on that machine does not run the setup again.
  const u = await startThread(app, { environmentId: envId, machineId: t.machineId });
  expect(errorOf(app, u.id)).toBe("");
  expect(readFileSync(join(homeOf(u.cwd!), "setup-runs"), "utf8")).toBe("run\n");
  await ready(envId, before);
});

test("a failing setup fails the build with its output; fixing the script and rebuilding recovers", async () => {
  const r = await api<EnvBody>(app, "POST", "/v1/environments", {
    name: "broken",
    repo: { url: src.url },
    setup: "echo before the failure\nfalse\necho never printed",
    build: false,
  });
  const id = r.body.environment.id;
  expect(r.body.environment).toMatchObject({ status: "none", build: null });

  const started = await api<{ build: EnvironmentBuild }>(app, "POST", `/v1/environments/${id}/build`);
  expect(started.body.build).toMatchObject({ status: "queued", reason: "rebuild" });
  // Asking again while it runs answers the same build.
  expect((await api<{ build: EnvironmentBuild }>(app, "POST", `/v1/environments/${id}/build`)).body.build.id).toBe(started.body.build.id);
  const failed = await until(async () => {
    const e = await getEnv(id);
    return e.status === "failed" && e;
  });
  expect(failed.build).toMatchObject({ status: "failed", error: "setup exited with code 1" });
  expect(failed.snapshot).toBeNull();
  const log = (await api<EnvironmentBuildResponse>(app, "GET", `/v1/environments/${id}/builds/${failed.build!.id}`)).body.log;
  expect(log).toContain("before the failure");
  expect(log).not.toContain("never printed");
  expect(log).toContain("[build] failed: setup exited with code 1");
  await until(() => !app.control.listMachines().some((m) => m.name === "env-build-broken"));

  // A thread on a broken environment fails with the script's output, and does not start build after build.
  const t = await startThread(app, { environmentId: id });
  expect(t.status).toBe("error");
  expect(errorOf(app, t.id)).toContain("environment setup exited with code 1: before the failure");
  expect((await getEnv(id)).build!.id).toBe(failed.build!.id);

  await api(app, "PATCH", `/v1/environments/${id}`, { setup: "echo fixed > fixed.txt" });
  const e = await ready(id, failed.build!.id);
  expect(e.build!.reason).toBe("spec");
  const ok = await startThread(app, { environmentId: id });
  expect(readFileSync(join(ok.cwd!, "fixed.txt"), "utf8")).toBe("fixed\n");
});

test("an environment that was never built is set up on first use, and built in the background", async () => {
  const r = await api<EnvBody>(app, "POST", "/v1/environments", { name: "lazy", repo: { url: src.url, ref: "side" }, setup: "echo lazy > lazy.txt", build: false });
  const id = r.body.environment.id;
  const t = await startThread(app, { environmentId: id });
  expect(errorOf(app, t.id)).toBe("");
  expect(readFileSync(join(t.cwd!, "lazy.txt"), "utf8")).toBe("lazy\n");
  expect(git(t.cwd!, "rev-parse", "--abbrev-ref", "HEAD")).toBe("side");
  const e = await ready(id);
  expect(e.build!.reason).toBe("first-use");
});

test("validation, partial env updates, repo-less environments, and delete", async () => {
  const bad = async (body: object) => (await api(app, "POST", "/v1/environments", body)).status;
  expect(await bad({ repo: { url: src.url } })).toBe(400);
  expect(await bad({ name: "service", repo: { url: src.url } })).toBe(400); // name taken
  expect(await bad({ name: "x", repo: { url: src.url }, size: "huge" })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { "BAD NAME": "1" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { PATH: "/tmp/evil" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { LD_PRELOAD: "/tmp/evil.so" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { NODE_OPTIONS: "--require=/tmp/x" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { CMUX_SOCKET_PATH: "/tmp/x" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { OPENAI_API_KEY: "sk-1" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { GITHUB_TOKEN: "ghp_1" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { DATABASE_URL: "postgres://u:p@h/db" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, env: { SENTRY_DSN: "https://k@o.ingest.sentry.io/1" } })).toBe(400);
  expect(await bad({ name: "x", repo: { url: src.url }, spares: 99 })).toBe(400);
  expect((await api(app, "PATCH", "/v1/environments/env_nope", {})).status).toBe(404);

  // Repo-less environment (e.g., global .env variables) + partial setEnv/removeEnv updates.
  const noRepo = await api<EnvBody>(app, "POST", "/v1/environments", {
    name: "env-only",
    env: { FIRST: "one", SECOND: "two" },
  });
  expect(noRepo.status).toBe(200);
  const noRepoId = noRepo.body.environment.id;
  expect(noRepo.body.environment.envKeys).toEqual(["FIRST", "SECOND"]);
  expect(noRepo.body.environment.status).toBe("none");
  expect((await api(app, "PATCH", `/v1/environments/${noRepoId}`, { setEnv: { STRIPE_KEY: "sk_live_1" } })).status).toBe(400);
  expect((await api(app, "PATCH", `/v1/environments/${noRepoId}`, { setEnv: { DYLD_INSERT_LIBRARIES: "/x" } })).status).toBe(400);

  const patched = await api<EnvBody>(app, "PATCH", `/v1/environments/${noRepoId}`, {
    setEnv: { THIRD: "three" },
    removeEnv: ["FIRST"],
  });
  expect(patched.status).toBe(200);
  expect(patched.body.environment.envKeys).toEqual(["SECOND", "THIRD"]);
  expect((await api(app, "DELETE", `/v1/environments/${noRepoId}`)).status).toBe(200);

  expect((await api(app, "DELETE", `/v1/environments/${envId}`)).status).toBe(200);
  expect((await api(app, "GET", `/v1/environments/${envId}`)).status).toBe(404);
  expect((await api(app, "GET", `/v1/environments/${envId}/builds`)).status).toBe(404);
  const t = await startThread(app, { environmentId: envId });
  expect(t.status).toBe("error");
  expect(errorOf(app, t.id)).toContain("no environment");
});

test("environments survive a control plane restart; a build that was running is marked failed", async () => {
  const opts = { port: 0, dataDir: join(root, "data2"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [environments, repos] };
  const main = app;
  let id = "";
  let buildId = "";
  app = await start(opts);
  try {
    const r = await api<EnvBody>(app, "POST", "/v1/environments", { name: "slow", repo: { url: src.url }, setup: "sleep 30" });
    id = r.body.environment.id;
    const building = await until(async () => {
      const e = await getEnv(id);
      return e.build?.status === "setup" && e;
    });
    buildId = building.build!.id;
  } finally {
    app.stop();
  }
  app = await start(opts);
  try {
    const e = await getEnv(id);
    expect(e).toMatchObject({ name: "slow", status: "failed", snapshot: null });
    expect(e.build).toMatchObject({ id: buildId, status: "failed", error: "interrupted by a control plane restart" });
  } finally {
    app.stop();
    app = main;
  }
});

test("env values and gitToken are sealed at rest under CLOUD_TS_SEAL_KEY and legacy plaintext rows are scrubbed on restart", async () => {
  const sealedDir = join(root, "data-sealed");
  const opts = {
    port: 0,
    dataDir: sealedDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
    env: { CLOUD_TS_SEAL_KEY: "test-env-seal-key-1" },
  };
  const main = app;
  let id = "";
  app = await start(opts);
  try {
    const r = await api<EnvBody>(app, "POST", "/v1/environments", {
      name: "sealed-env",
      env: { APP_MODE: "staging-secret-value" },
      gitToken: "ghp_sealed_token_123",
    });
    expect(r.status).toBe(200);
    id = r.body.environment.id;
    // Wait for async AES-256-GCM seal writes to land in `sealed`.
    await until(
      () =>
        app.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store = 'env.vars'").some((row) => row.k === id) &&
        app.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store = 'env.gitTokens'").some((row) => row.k === id),
    );
    const plainRows = JSON.stringify(app.sql.all("SELECT json FROM env_environments"));
    const sealedRows = JSON.stringify(app.sql.all("SELECT store, k, v FROM sealed WHERE store IN ('env.vars', 'env.gitTokens')"));
    expect(plainRows).not.toContain("staging-secret-value");
    expect(plainRows).not.toContain("ghp_sealed_token_123");
    expect(sealedRows).not.toContain("staging-secret-value");
    expect(sealedRows).not.toContain("ghp_sealed_token_123");

    // Simulate a legacy row that still had plaintext env/gitToken in env_environments.
    const legacy = {
      id: "env_legacy",
      name: "legacy-env",
      teamId: null,
      createdBy: null,
      repo: { url: "", owner: "", name: "" },
      setup: "",
      env: { LEGACY_VAR: "legacy-plaintext-val" },
      gitToken: "ghp_legacy_plaintext",
      size: "sm",
      spares: 0,
      maxAgeMs: null,
      fetchOnStart: false,
      snapshot: null,
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };
    app.sql.run("INSERT INTO env_environments (id, team_id, name, json) VALUES (?, ?, ?, ?)", legacy.id, null, legacy.name, JSON.stringify(legacy));
  } finally {
    app.stop();
  }

  app = await start(opts);
  try {
    // Sealed env survives restart intact.
    const restored = await getEnv(id);
    expect(restored).toMatchObject({ name: "sealed-env", envKeys: ["APP_MODE"], hasGitToken: true });
    // Legacy plaintext row was migrated to sealed storage and scrubbed from env_environments.
    const legacyRestored = await getEnv("env_legacy");
    expect(legacyRestored).toMatchObject({ name: "legacy-env", envKeys: ["LEGACY_VAR"], hasGitToken: true });
    await until(
      () =>
        app.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store = 'env.vars'").some((row) => row.k === "env_legacy") &&
        app.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store = 'env.gitTokens'").some((row) => row.k === "env_legacy"),
    );
    const afterPlain = JSON.stringify(app.sql.all("SELECT json FROM env_environments"));
    expect(afterPlain).not.toContain("legacy-plaintext-val");
    expect(afterPlain).not.toContain("ghp_legacy_plaintext");

    // Deleting an environment removes its sealed rows too.
    expect((await api(app, "DELETE", `/v1/environments/${id}`)).status).toBe(200);
    await until(
      () =>
        !app.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store = 'env.vars'").some((row) => row.k === id) &&
        !app.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store = 'env.gitTokens'").some((row) => row.k === id),
    );
  } finally {
    app.stop();
    app = main;
  }
});
