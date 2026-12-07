// test-category: guard why=automatic background snapshots in Cloud v2 must warm subsequent repo threads safely without user setup, honor plan caps and auth boundaries, update on new/rebased commits, recover from failed setup or lost snapshots, and stay inactive when environments is not enabled
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import type { Principal } from "@cloud-ts/protocol";
import type { EnvironmentInfo } from "@cloud-ts/protocol/ext/env";
import { environments } from "../server/control/src/features/environments.ts";
import { SPARE_TEAM } from "../server/control/src/features/machines-lifecycle.ts";
import { repos } from "../server/control/src/features/repos.ts";
import type { Feature } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { Refused } from "../server/control/src/refusal.ts";
import { type App, api, errorOf, git, makeRepo, startThread, texts, tmp, until } from "./repo-fixture.ts";

setDefaultTimeout(60_000);

let app: App;
const root = tmp("cloud-ts-auto-snaps-");
const dataDir = join(root, "data");
const src = makeRepo(join(root, "src"), "acme", "web");

const listEnvs = async (target = app) => (await api<{ environments: EnvironmentInfo[] }>(target, "GET", "/v1/environments")).body.environments;
const snapshots = (dir = dataDir) => (existsSync(join(dir, "machines", "_snapshots")) ? readdirSync(join(dir, "machines", "_snapshots")) : []);
const machineOf = (id: string | null, target = app) => target.control.getMachine(id!)!;

beforeAll(async () => {
  src.commit("app.txt", "v1\n");
  app = await start({
    port: 0,
    dataDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
    env: {
      ...process.env,
      // Deterministic stand-in for dependency pre-warming (also mutates a tracked file to prove tracked edits are reverted).
      CLOUD_TS_AUTO_SETUP_SCRIPT: "echo warmed > .auto-warmed; echo dirty >> app.txt; printf '%s' \"${CLOUD_TS_GITHUB_SOCK:-}\" > .saw-github-sock",
    },
  });
});

afterAll(() => {
  app.stop();
  rmSync(root, { recursive: true, force: true });
});

let autoEnvId = "";

test("first repo thread starts immediately and triggers an automatic background snapshot; later threads boot warm from it", async () => {
  const first = await startThread(app, { repo: { url: src.url }, size: "md" });
  expect(errorOf(app, first.id)).toBe("");
  expect(texts(app, first.id)).toBe("ok");
  // First chat did not wait for a snapshot: it cloned directly on its own machine.
  expect(machineOf(first.machineId).environmentId ?? null).toBeNull();

  // In the background, an automatic environment snapshot is created and built at base size "sm".
  const built = await until(async () => {
    const e = (await listEnvs()).find((row) => row.auto && row.repo.name === "web");
    return e?.status === "ready" ? e : false;
  });
  autoEnvId = built.id;
  expect(built.auto).toBe(true);
  expect(built.name).toBe("acme/web (auto)");
  expect(built.size).toBe("sm");
  expect(built.build?.reason).toBe("auto");
  expect(built.snapshot).not.toBeNull();
  expect(snapshots()).toHaveLength(1);

  // Push a newer commit and a branch after the snapshot was taken.
  const head2 = src.commit("after.txt", "after snapshot\n");
  src.git("checkout", "-q", "-b", "topic");
  const topicHead = src.commit("topic.txt", "on topic\n");
  src.git("checkout", "-q", "main");

  // Second thread on the same repo (omitting size) boots warm at "sm", keeps pre-warmed files,
  // reverted tracked edits, isolated auto-setup env, and fast-forwards to the newest commit on main.
  const second = await startThread(app, { repo: { url: src.url } });
  expect(errorOf(app, second.id)).toBe("");
  expect(texts(app, second.id)).toBe("ok");
  expect(machineOf(second.machineId).environmentId).toBe(autoEnvId);
  expect(machineOf(second.machineId).size).toBe("sm");
  expect(readFileSync(join(second.cwd!, ".auto-warmed"), "utf8")).toBe("warmed\n");
  expect(readFileSync(join(second.cwd!, ".saw-github-sock"), "utf8")).toBe("");
  expect(readFileSync(join(second.cwd!, "app.txt"), "utf8")).toBe("v1\n");
  expect(readFileSync(join(second.cwd!, "after.txt"), "utf8")).toBe("after snapshot\n");
  expect(git(second.cwd!, "rev-parse", "HEAD")).toBe(head2);
  const cards = app.store.events(second.id).filter((e) => e.ev.t === "tool");
  expect((cards[0]!.ev as { detail?: string }).detail).toBe("from automatic snapshot");

  // Asking for another branch still boots from the shared repo snapshot and checks out that branch.
  const onBranch = await startThread(app, { repo: { url: src.url, ref: "topic" } });
  expect(errorOf(app, onBranch.id)).toBe("");
  expect(machineOf(onBranch.machineId).environmentId).toBe(autoEnvId);
  expect(readFileSync(join(onBranch.cwd!, ".auto-warmed"), "utf8")).toBe("warmed\n");
  expect(readFileSync(join(onBranch.cwd!, "topic.txt"), "utf8")).toBe("on topic\n");
  expect(git(onBranch.cwd!, "rev-parse", "HEAD")).toBe(topicHead);

  // Force-pushed / rebased upstream branch updates cleanly on warm auto-snapshot boot instead of staying stale.
  src.git("commit", "--amend", "-m", "rewritten main");
  const rewrittenHead = src.git("rev-parse", "HEAD");
  expect(rewrittenHead).not.toBe(head2);
  const afterRebase = await startThread(app, { repo: { url: src.url } });
  expect(errorOf(app, afterRebase.id)).toBe("");
  expect(machineOf(afterRebase.machineId).environmentId).toBe(autoEnvId);
  expect(git(afterRebase.cwd!, "rev-parse", "HEAD")).toBe(rewrittenHead);
});

test("an automatic snapshot that ages out rebuilds in the background while threads keep booting from it", async () => {
  const before = (await listEnvs()).find((e) => e.id === autoEnvId)!;
  await api(app, "PATCH", `/v1/environments/${autoEnvId}`, { maxAgeMs: 1 });
  await Bun.sleep(5);
  const stale = (await listEnvs()).find((e) => e.id === autoEnvId)!;
  expect(stale.status).toBe("stale");
  expect(stale.staleReason).toBe("age");
  expect(stale.auto).toBe(true);

  const t = await startThread(app, { repo: { url: src.url } });
  expect(errorOf(app, t.id)).toBe("");
  expect(machineOf(t.machineId).environmentId).toBe(autoEnvId);

  const refreshed = await until(async () => {
    const e = (await listEnvs()).find((row) => row.id === autoEnvId);
    return e && e.build && e.build.id !== before.build!.id && e.build.status === "ready" ? e : false;
  });
  expect(refreshed.build!.reason).toBe("age");
  await api(app, "PATCH", `/v1/environments/${autoEnvId}`, { maxAgeMs: null });
});

test("a lost automatic snapshot falls back to a normal clone and rebuilds in the background", async () => {
  const before = (await listEnvs()).find((e) => e.id === autoEnvId)!;
  for (const s of snapshots()) rmSync(join(dataDir, "machines", "_snapshots", s), { recursive: true, force: true });

  const t = await startThread(app, { repo: { url: src.url } });
  expect(errorOf(app, t.id)).toBe("");
  expect(machineOf(t.machineId).environmentId ?? null).toBeNull();
  expect(readFileSync(join(t.cwd!, "after.txt"), "utf8")).toBe("after snapshot\n");

  const rebuilt = await until(async () => {
    const e = (await listEnvs()).find((row) => row.id === autoEnvId);
    return e && e.build && e.build.id !== before.build!.id && e.status === "ready" ? e : false;
  });
  expect(rebuilt.build!.reason).toBe("lost");
});

test("promoting an automatic environment rebuilds with specHash change and does not collide with custom env names", async () => {
  // Bare repo name is free for a custom environment even while the auto env exists.
  const custom = await api<{ environment: EnvironmentInfo }>(app, "POST", "/v1/environments", {
    name: "acme/web",
    repo: { url: src.url },
    setup: "echo explicit > .explicit-setup",
    build: false,
  });
  expect(custom.status).toBe(200);
  await api(app, "DELETE", `/v1/environments/${custom.body.environment.id}`);

  // Promoting the auto env (even with empty setup) changes specHash and triggers a rebuild.
  const beforeBuildId = (await listEnvs()).find((e) => e.id === autoEnvId)!.build!.id;
  const patched = await api<{ environment: EnvironmentInfo }>(app, "PATCH", `/v1/environments/${autoEnvId}`, {
    setup: "echo custom > .custom-setup",
  });
  expect(patched.status).toBe(200);
  expect(patched.body.environment.auto).toBeUndefined();

  await until(async () => {
    const e = (await listEnvs()).find((row) => row.id === autoEnvId);
    return e?.status === "ready" && e.build?.id !== beforeBuildId && e.build?.reason === "spec" ? e : false;
  });

  // Explicit environmentId uses the promoted custom environment.
  const t = await startThread(app, { environmentId: autoEnvId });
  expect(errorOf(app, t.id)).toBe("");
  expect(machineOf(t.machineId).environmentId).toBe(autoEnvId);
  expect(readFileSync(join(t.cwd!, ".custom-setup"), "utf8")).toBe("custom\n");
});

test("failed auto-setup is best-effort and still snapshots the clean repo checkout", async () => {
  const isolated = join(root, "best-effort");
  const repo2 = makeRepo(join(isolated, "src"), "acme", "flaky");
  repo2.commit("hello.txt", "hi\n");
  const app2 = await start({
    port: 0,
    dataDir: join(isolated, "data"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
    env: { ...process.env, CLOUD_TS_AUTO_SETUP_SCRIPT: "echo boom >&2; exit 1" },
  });
  try {
    const first = await startThread(app2, { repo: { url: repo2.url } });
    expect(errorOf(app2, first.id)).toBe("");
    const readyEnv = await until(async () => {
      const e = (await listEnvs(app2)).find((row) => row.auto);
      return e?.status === "ready" ? e : false;
    });
    expect(readyEnv.snapshot).not.toBeNull();
    const second = await startThread(app2, { repo: { url: repo2.url } });
    expect(errorOf(app2, second.id)).toBe("");
    expect(machineOf(second.machineId, app2).environmentId).toBe(readyEnv.id);
    expect(readFileSync(join(second.cwd!, "hello.txt"), "utf8")).toBe("hi\n");
  } finally {
    app2.stop();
  }
});

test("plan maxActive=1 allows background auto-builds, hides build VMs, and a refusal never wipes the healthy snapshot", async () => {
  const isolated = join(root, "plan-cap");
  const repoCap = makeRepo(join(isolated, "src"), "acme", "capped");
  repoCap.commit("a.txt", "a\n");
  const team: Principal = { kind: "user", userId: "u_cap", teamId: "team_plus", role: "member" };
  let appCap!: App;
  const maxOne: Feature = {
    name: "test-max-one",
    authenticate: () => team,
    admitMachine(a) {
      if (!a.teamId || a.teamId === SPARE_TEAM || a.pooled) return;
      const active = appCap.control.listMachines(null).filter((m) => m.teamId === a.teamId && !m.pooled && m.state !== "deleted" && m.state !== "paused").length;
      if (active >= 1) throw new Refused("cloud_machine_limit", "plan runs 1 machine at once", { active, max_active: 1 }, 409);
    },
  };
  appCap = await start({
    port: 0,
    dataDir: join(isolated, "data"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [maxOne, environments, repos],
    env: { ...process.env, CLOUD_TS_AUTO_SETUP_SCRIPT: "echo cap > .warmed" },
  });
  try {
    // First thread occupies team_plus's 1 active slot; the background auto-build runs under SPARE_TEAM and still succeeds.
    const firstDone = await startThread(appCap, { repo: { url: repoCap.url } });
    expect(errorOf(appCap, firstDone.id)).toBe("");

    // Wait for the auto-snapshot to finish while thread 1's machine is still running.
    const envRow = await until(async () => {
      const e = (await listEnvs(appCap)).find((row) => row.auto && row.teamId === team.teamId);
      return e?.status === "ready" ? e : false;
    });
    expect(envRow.snapshot).not.toBeNull();
    // Build VMs never show up in the team's machine list.
    expect(appCap.control.listMachines(team).every((m) => !m.name.startsWith("env-build-"))).toBe(true);

    // Starting a second thread while at maxActive=1 is refused without wiping the healthy snapshot.
    const blockedDone = await startThread(appCap, { repo: { url: repoCap.url } });
    expect(blockedDone.status).toBe("error");
    expect(errorOf(appCap, blockedDone.id)).toContain("1 machine at once");
    const afterRefusal = (await listEnvs(appCap)).find((row) => row.id === envRow.id)!;
    expect(afterRefusal.status).toBe("ready");
    expect(afterRefusal.snapshot?.buildId).toBe(envRow.snapshot!.buildId);
  } finally {
    appCap.stop();
  }
});

test("unreachable or revoked remote fails auto-snapshot start closed and deletes the booted snapshot machine", async () => {
  const isolated = join(root, "revoked");
  const repoRevoked = makeRepo(join(isolated, "src"), "acme", "revoked");
  repoRevoked.commit("secret.txt", "private\n");
  const appRev = await start({
    port: 0,
    dataDir: join(isolated, "data"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
    env: { ...process.env, CLOUD_TS_AUTO_SETUP_SCRIPT: "echo ok > .warmed" },
  });
  try {
    const first = await startThread(appRev, { repo: { url: repoRevoked.url } });
    expect(errorOf(appRev, first.id)).toBe("");
    await until(async () => {
      const e = (await listEnvs(appRev)).find((row) => row.auto);
      return e?.status === "ready" ? e : false;
    });
    const machinesBefore = new Set(appRev.control.listMachines(null).map((m) => m.id));

    // Remove the remote repository so git fetch fails (simulating deleted/revoked upstream access).
    rmSync(repoRevoked.dir, { recursive: true, force: true });
    const denied = await startThread(appRev, { repo: { url: repoRevoked.url } });
    expect(denied.status).toBe("error");
    expect(denied.machineId).toBeNull();
    const errEv = appRev.store.events(denied.id).find((e) => e.ev.t === "error");
    expect(errEv?.ev.t === "error" && errEv.ev.code).toBe("cloud_start_failed");
    // The newly booted snapshot VM was destroyed so the caller cannot exec into the stale checkout.
    const machinesAfter = appRev.control.listMachines(null).map((m) => m.id);
    expect(machinesAfter.filter((id) => !machinesBefore.has(id))).toEqual([]);
  } finally {
    appRev.stop();
  }
});

test("per-request gitToken, embedded URL credentials, CLOUD_TS_AUTO_SNAPSHOTS=off, and repos-only servers never create auto-snapshots", async () => {
  const isolated = join(root, "opt-out");
  const repo3 = makeRepo(join(isolated, "src"), "acme", "private");
  repo3.commit("secret.txt", "shh\n");
  const app3 = await start({
    port: 0,
    dataDir: join(isolated, "data"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
  });
  try {
    const withTok = await startThread(app3, { repo: { url: repo3.url }, gitToken: "per-request-tok" });
    expect(errorOf(app3, withTok.id)).toBe("");
    await Bun.sleep(50);
    expect(await listEnvs(app3)).toEqual([]);

    // Embedded credentials in a repo URL must never be saved into env_environments.
    const withUrlCred = await startThread(app3, { repo: { url: "https://x-access-token:ghp_secret123@127.0.0.1:1/acme/private.git" } });
    expect(withUrlCred.status).toBe("error");
    await Bun.sleep(50);
    expect(await listEnvs(app3)).toEqual([]);
  } finally {
    app3.stop();
  }

  const appOff = await start({
    port: 0,
    dataDir: join(isolated, "data-off"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [environments, repos],
    env: { ...process.env, CLOUD_TS_AUTO_SNAPSHOTS: "off" },
  });
  try {
    const t = await startThread(appOff, { repo: { url: repo3.url } });
    expect(errorOf(appOff, t.id)).toBe("");
    await Bun.sleep(50);
    expect(await listEnvs(appOff)).toEqual([]);
  } finally {
    appOff.stop();
  }

  // A control plane that registers `repos` without `environments` must not activate Envs or spawn build VMs.
  const appReposOnly = await start({
    port: 0,
    dataDir: join(isolated, "data-repos-only"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [repos],
  });
  try {
    const t = await startThread(appReposOnly, { repo: { url: repo3.url } });
    expect(errorOf(appReposOnly, t.id)).toBe("");
    await Bun.sleep(50);
    expect(snapshots(join(isolated, "data-repos-only"))).toEqual([]);
  } finally {
    appReposOnly.stop();
  }
});
