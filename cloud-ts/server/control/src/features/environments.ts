import type { MachineInfo, MachineSize, Principal, ThreadInfo } from "@cloud-ts/protocol";
import { SIZES, newId } from "@cloud-ts/protocol";
import {
  ENV_NS,
  type EnvironmentBuild,
  type EnvironmentBuildNotice,
  type EnvironmentBuildReason,
  type EnvironmentBuildResponse,
  type EnvironmentBuildStatus,
  type EnvironmentCreateRequest,
  type EnvironmentInfo,
  type EnvironmentUpdateRequest,
} from "@cloud-ts/protocol/ext/env";
import type { RepoEnsureResult, RepoThreadRequest } from "@cloud-ts/protocol/ext/repo";
import { visibleTo } from "../control.ts";
import { Refused } from "../refusal.ts";
import { SPARE_TEAM } from "./machines-lifecycle.ts";
import {
  type RepoReadyEvent,
  type ResolvedRepo,
  cloneFailureText,
  ensureOnMachine,
  gitCredential,
  markThreadRepoPrepared,
  note,
  publicGitText,
  repoReadyHooks,
  resolveRepo,
  runOnMachine,
  sessionEnvHooks,
  threadRepo,
} from "./repos.ts";
import { snapshotMachine } from "./snapshot-hooks.ts";
import type { Feature, FeatureCtx, Routes } from "./types.ts";

// Environments: a named repo + setup script (+ env vars). A build boots a machine, clones the
// repo, runs the setup script and snapshots the machine. A new thread that names the environment
// boots from that snapshot (`placeThread`), or claims a spare machine already booted from it, so
// the repo and its dependencies are there before the agent starts.
//
// Automatic repo snapshots: a thread that names a repository without an explicit environment or
// machine also gets a background snapshot automatically after its first successful clone (when
// the driver supports snapshots and CLOUD_TS_AUTO_SNAPSHOTS is not off). Later threads on the
// same repository boot warm from that snapshot and fast-forward to the latest commits/ref, while
// stale snapshots rebuild silently in the background.
//
// Stale snapshots: a snapshot remembers the definition it was built from. When the definition
// changes, or the snapshot is older than its max age, threads still boot from it (and fetch the
// repo first) while a rebuild runs in the background. A snapshot that will not boot is dropped
// and rebuilt; until a snapshot exists, a thread sets the environment up on its own machine.

const json = (v: unknown, status = 200) => Response.json(v, { status });

const DEFAULT_MAX_AGE_MS = 7 * 24 * 3600_000;
const DEFAULT_BOOT_TIMEOUT_MS = 10 * 60_000;
const DEFAULT_SETUP_TIMEOUT_MS = 30 * 60_000;
const DEFAULT_AUTO_SETUP_TIMEOUT_MS = 10 * 60_000;
/** A failed build of an unchanged definition is not started again by thread starts this soon. */
const FAILED_RETRY_MS = 60 * 60_000;
const MAX_LOG_CHARS = 2_000_000;
const MAX_SPARES = 5;

/** Best-effort dependency pre-warming for automatic repo snapshots (frozen lockfiles only; never runs repository scripts). */
const AUTO_SETUP_SCRIPT = `set -e
if [ -f package.json ] && { [ -f bun.lock ] || [ -f bun.lockb ]; } && command -v bun >/dev/null 2>&1; then
  bun install --frozen-lockfile --ignore-scripts
elif [ -f package.json ] && [ -f pnpm-lock.yaml ] && command -v pnpm >/dev/null 2>&1; then
  pnpm install --frozen-lockfile --ignore-scripts
elif [ -f package.json ] && [ -f yarn.lock ] && command -v yarn >/dev/null 2>&1; then
  if [ ! -f .yarnrc.yml ] || ! grep -Eq '^[[:space:]]*yarnPath[[:space:]]*:' .yarnrc.yml; then
    YARN_ENABLE_SCRIPTS=false yarn install --frozen-lockfile --ignore-scripts
  fi
elif [ -f package.json ] && [ -f package-lock.json ] && command -v npm >/dev/null 2>&1; then
  npm ci --ignore-scripts --no-audit --no-fund
fi
if [ -f Cargo.toml ] && [ -f Cargo.lock ] && command -v cargo >/dev/null 2>&1; then
  cargo fetch --locked
fi
if [ -f go.mod ] && command -v go >/dev/null 2>&1; then
  go mod download
fi
if [ -f uv.lock ] && command -v uv >/dev/null 2>&1; then
  uv sync --frozen --no-build --no-install-project
fi`;

const REPO_URL_OK = /^(?:https?:\/\/|ssh:\/\/|git:\/\/|file:\/\/|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:)\S+$/;
const URL_HAS_USERINFO = /^(?:https?|git):\/\/[^/@\s]+@/i;
const hasUrlCredentials = (url: string): boolean => URL_HAS_USERINFO.test(url.trim());

function canonicalRepoUrl(url: string): string {
  return url
    .trim()
    .replace(/^(\w+:\/\/)[^/@\s]+@/, "$1")
    .replace(/[?#].*$/, "")
    .replace(/\/+$/, "")
    .replace(/\.git$/i, "")
    .toLowerCase();
}

type Snapshot = { id: string; specHash: string; builtAt: number; head: string | null; buildId: string };
type Env = {
  id: string;
  name: string;
  teamId: string | null;
  createdBy: string | null;
  repo: ResolvedRepo;
  setup: string;
  env: Record<string, string>;
  gitToken: string | null;
  size: MachineSize;
  spares: number;
  maxAgeMs: number | null;
  fetchOnStart: boolean;
  auto?: boolean;
  /** True when an automatic snapshot required team credentials to clone (re-checked before warm boot). */
  requiresAuth?: boolean;
  snapshot: Snapshot | null;
  createdAt: number;
  updatedAt: number;
};
type Build = Omit<EnvironmentBuild, "logBytes"> & { specHash: string };

class BadRequest extends Error {}

function fnv(s: string, seed: number) {
  let h = seed;
  for (let i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 16777619);
  return (h >>> 0).toString(16).padStart(8, "0");
}

/** Everything a snapshot depends on. The git token and the spare count are not part of it. */
function specHash(e: Env) {
  const s = JSON.stringify([e.repo.url, e.repo.ref ?? null, e.setup, Object.entries(e.env).sort(([a], [b]) => (a < b ? -1 : 1)), e.size, !!e.auto]);
  return fnv(s, 2166136261) + fnv(s, 0x9747b28c);
}

function withTimeout<T>(p: Promise<T>, ms: number, what: string, signal?: AbortSignal): Promise<T> {
  if (signal?.aborted) return Promise.reject(new Error(`${what} aborted`));
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(new Error(`${what} aborted`));
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      reject(new Error(`${what} timed out after ${ms} ms`));
    }, ms);
    timer.unref?.();
    signal?.addEventListener("abort", onAbort, { once: true });
    p.then(
      (v) => {
        clearTimeout(timer);
        signal?.removeEventListener("abort", onAbort);
        resolve(v);
      },
      (e) => {
        clearTimeout(timer);
        signal?.removeEventListener("abort", onAbort);
        reject(e);
      },
    );
  });
}

class Envs {
  /** envId -> the build running now. */
  private active = new Map<string, Build>();
  private logChars = new Map<string, number>();
  private refills = new Map<string, Promise<void>>();
  private setups = new Map<string, Promise<void>>();
  /** machineId -> auto snapshot placement awaiting prepareAuto on the placed thread. */
  private autoPlaced = new Map<string, { envId: string; placedAt: number }>();
  /** In-flight async credential checks before creating an automatic snapshot env. */
  private pendingAutoCreates = new Set<string>();
  private stopController = new AbortController();
  private stopped = false;

  constructor(private readonly ctx: FeatureCtx) {
    ctx.sql.exec(`
      CREATE TABLE IF NOT EXISTS env_environments (id TEXT PRIMARY KEY, team_id TEXT, name TEXT NOT NULL, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS env_builds (id TEXT PRIMARY KEY, env_id TEXT NOT NULL, started_at INTEGER NOT NULL, json TEXT NOT NULL, log TEXT NOT NULL DEFAULT '');
      CREATE INDEX IF NOT EXISTS env_builds_env ON env_builds (env_id, started_at);
      CREATE TABLE IF NOT EXISTS env_spares (machine_id TEXT PRIMARY KEY, env_id TEXT NOT NULL, snapshot_id TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS env_prepared (machine_id TEXT NOT NULL, env_id TEXT NOT NULL, spec_hash TEXT NOT NULL, PRIMARY KEY (machine_id, env_id));
      CREATE TABLE IF NOT EXISTS env_threads (thread_id TEXT PRIMARY KEY, env_id TEXT NOT NULL);
    `);
  }

  /** After a restart: builds that were running are over, and spares whose machine is gone are forgotten. */
  recover() {
    this.stopped = false;
    this.stopController = new AbortController();
    const { sql, control } = this.ctx;
    for (const r of sql.all<{ json: string }>("SELECT json FROM env_builds")) {
      const b = JSON.parse(r.json) as Build;
      if (b.status === "ready" || b.status === "failed") continue;
      this.saveBuild({ ...b, status: "failed", error: "interrupted by a control plane restart", finishedAt: Date.now() });
    }
    for (const r of sql.all<{ machine_id: string }>("SELECT machine_id FROM env_spares"))
      if (!control.getMachine(r.machine_id)) sql.run("DELETE FROM env_spares WHERE machine_id = ?", r.machine_id);
  }

  shutdown() {
    this.stopped = true;
    this.stopController.abort();
    this.autoPlaced.clear();
    this.pendingAutoCreates.clear();
  }

  private autoSnapshotsOn(): boolean {
    const flag = this.ctx.env.CLOUD_TS_AUTO_SNAPSHOTS;
    if (flag === "0" || flag === "off" || flag === "false") return false;
    return this.ctx.driver.capabilities.snapshot;
  }

  /** Find the team's automatic snapshot environment matching `repo` (never matches custom envs or other teams). */
  matchAutoEnv(repo: ResolvedRepo, teamId: string | null): Env | undefined {
    const target = canonicalRepoUrl(repo.url);
    return this.ctx.sql
      .all<{ json: string }>("SELECT json FROM env_environments")
      .map((r) => JSON.parse(r.json) as Env)
      .find((e) => e.auto === true && (e.teamId ?? null) === (teamId ?? null) && !!e.repo.url && canonicalRepoUrl(e.repo.url) === target);
  }

  // ---------- records ----------

  get(id: string): Env | undefined {
    const r = this.ctx.sql.get<{ json: string }>("SELECT json FROM env_environments WHERE id = ?", id);
    return r && (JSON.parse(r.json) as Env);
  }

  /** By id or by name, among the environments the principal may see. */
  find(ref: string, p: Principal | null): Env | undefined {
    const byId = this.get(ref);
    if (byId) return visibleTo(p, byId.teamId) ? byId : undefined;
    return this.list(p).find((e) => e.name === ref);
  }

  list(p: Principal | null): Env[] {
    return this.ctx.sql
      .all<{ json: string }>("SELECT json FROM env_environments")
      .map((r) => JSON.parse(r.json) as Env)
      .filter((e) => visibleTo(p, e.teamId))
      .sort((a, b) => a.createdAt - b.createdAt);
  }

  save(e: Env) {
    this.ctx.sql.run("INSERT OR REPLACE INTO env_environments (id, team_id, name, json) VALUES (?, ?, ?, ?)", e.id, e.teamId, e.name, JSON.stringify(e));
  }

  private saveBuild(b: Build) {
    if (!this.get(b.environmentId)) return;
    // Keeps the log column: only the record changes.
    this.ctx.sql.run(
      "INSERT INTO env_builds (id, env_id, started_at, json) VALUES (?, ?, ?, ?) ON CONFLICT (id) DO UPDATE SET json = excluded.json",
      b.id,
      b.environmentId,
      b.startedAt,
      JSON.stringify(b),
    );
  }

  private log(b: Build, data: string) {
    if (!this.get(b.environmentId)) return;
    const n = this.logChars.get(b.id) ?? 0;
    if (n >= MAX_LOG_CHARS) return;
    const s = n + data.length > MAX_LOG_CHARS ? `${data.slice(0, MAX_LOG_CHARS - n)}\n[log truncated]\n` : data;
    this.logChars.set(b.id, n + data.length);
    this.ctx.sql.run("UPDATE env_builds SET log = log || ? WHERE id = ?", s, b.id);
  }

  private buildRows(where: string, ...params: string[]) {
    return this.ctx.sql
      .all<{ json: string; n: number }>(`SELECT json, length(log) AS n FROM env_builds WHERE ${where} ORDER BY started_at DESC, rowid DESC`, ...params)
      .map((r) => ({ build: JSON.parse(r.json) as Build, logBytes: r.n }));
  }

  private latest(envId: string): Build | undefined {
    return this.active.get(envId) ?? this.buildRows("env_id = ?", envId)[0]?.build;
  }

  buildInfo(b: Build, logBytes: number): EnvironmentBuild {
    const { specHash: _h, ...pub } = b;
    return { ...pub, logBytes };
  }

  builds(envId: string): EnvironmentBuild[] {
    return this.buildRows("env_id = ?", envId).map((r) => this.buildInfo(r.build, r.logBytes));
  }

  buildWithLog(envId: string, buildId: string, since: number): EnvironmentBuildResponse | undefined {
    const row = this.buildRows("env_id = ? AND id = ?", envId, buildId)[0];
    if (!row) return undefined;
    const from = Math.max(0, Math.min(since, row.logBytes));
    const log = this.ctx.sql.get<{ log: string }>("SELECT substr(log, ?) AS log FROM env_builds WHERE id = ?", from + 1, buildId)?.log ?? "";
    return { build: this.buildInfo(row.build, row.logBytes), log, logOffset: row.logBytes };
  }

  staleness(e: Env): "spec" | "age" | null {
    const s = e.snapshot;
    if (!s) return null;
    if (s.specHash !== specHash(e)) return "spec";
    const maxAge = e.maxAgeMs ?? Number(this.ctx.env.CLOUD_TS_ENV_MAX_AGE_MS ?? DEFAULT_MAX_AGE_MS);
    return maxAge > 0 && Date.now() - s.builtAt > maxAge ? "age" : null;
  }

  info(e: Env): EnvironmentInfo {
    const stale = this.staleness(e);
    const row = this.buildRows("env_id = ?", e.id)[0];
    const last = this.active.get(e.id) ?? row?.build;
    return {
      id: e.id,
      name: e.name,
      teamId: e.teamId,
      createdBy: e.createdBy,
      repo: e.repo,
      setup: e.setup,
      envKeys: Object.keys(e.env).sort(),
      hasGitToken: !!e.gitToken,
      size: e.size,
      spares: e.spares,
      maxAgeMs: e.maxAgeMs,
      fetchOnStart: e.fetchOnStart,
      ...(e.auto ? { auto: true } : {}),
      status: e.snapshot ? (stale ? "stale" : "ready") : this.active.has(e.id) ? "building" : last?.status === "failed" ? "failed" : "none",
      staleReason: stale,
      snapshot: e.snapshot && { builtAt: e.snapshot.builtAt, head: e.snapshot.head, buildId: e.snapshot.buildId },
      build: last ? this.buildInfo(last, row && row.build.id === last.id ? row.logBytes : 0) : null,
      createdAt: e.createdAt,
      updatedAt: e.updatedAt,
    };
  }

  /** The env a session of this environment gets (also the setup script's). */
  sessionEnv(e: Env, token: string | null | undefined): Record<string, string> {
    return { ...e.env, ...(token ? { GIT_TOKEN: token } : {}) };
  }

  // ---------- definition ----------

  /** Apply a create or update body to a record. Throws BadRequest. */
  apply(e: Env, b: EnvironmentUpdateRequest, p: Principal | null) {
    if (b.name !== undefined) {
      if (typeof b.name !== "string" || !b.name.trim() || b.name.length > 100) throw new BadRequest("name must be a non-empty string");
      const name = b.name.trim();
      if (this.list(p).some((o) => o.id !== e.id && o.name === name && o.teamId === e.teamId)) throw new BadRequest(`an environment named ${name} already exists`);
      e.name = name;
    }
    if (b.repo !== undefined) {
      if (b.repo === null) {
        e.repo = { url: "", owner: "", name: "" };
      } else {
        try {
          e.repo = resolveRepo(b.repo, this.ctx.env);
        } catch (err) {
          throw new BadRequest((err as Error).message);
        }
      }
    }
    if (b.setup !== undefined) {
      if (typeof b.setup !== "string") throw new BadRequest("setup must be a string");
      e.setup = b.setup;
    }
    if (b.env !== undefined) {
      if (!b.env || typeof b.env !== "object" || Array.isArray(b.env)) throw new BadRequest("env must be an object of strings");
      for (const [k, v] of Object.entries(b.env))
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(k) || typeof v !== "string") throw new BadRequest(`env.${k} must be a string with a valid name`);
      e.env = { ...b.env };
    }
    if (b.setEnv !== undefined) {
      if (!b.setEnv || typeof b.setEnv !== "object" || Array.isArray(b.setEnv)) throw new BadRequest("setEnv must be an object of strings");
      for (const [k, v] of Object.entries(b.setEnv))
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(k) || typeof v !== "string") throw new BadRequest(`setEnv.${k} must be a string with a valid name`);
      e.env = { ...e.env, ...b.setEnv };
    }
    if (b.removeEnv !== undefined) {
      if (!Array.isArray(b.removeEnv) || b.removeEnv.some((k) => typeof k !== "string")) throw new BadRequest("removeEnv must be an array of variable names");
      const next = { ...e.env };
      for (const k of b.removeEnv) delete next[k];
      e.env = next;
    }
    if (b.gitToken !== undefined) {
      if (b.gitToken !== null && typeof b.gitToken !== "string") throw new BadRequest("gitToken must be a string or null");
      e.gitToken = b.gitToken || null;
    }
    if (b.size !== undefined) {
      if (!(b.size in SIZES)) throw new BadRequest(`size must be one of ${Object.keys(SIZES).join(", ")}`);
      e.size = b.size;
    }
    if (b.spares !== undefined) {
      if (!Number.isInteger(b.spares) || b.spares < 0 || b.spares > MAX_SPARES) throw new BadRequest(`spares must be 0 to ${MAX_SPARES}`);
      e.spares = b.spares;
    }
    if (b.maxAgeMs !== undefined) {
      if (b.maxAgeMs !== null && (typeof b.maxAgeMs !== "number" || !(b.maxAgeMs >= 0))) throw new BadRequest("maxAgeMs must be a number of ms, 0 or null");
      e.maxAgeMs = b.maxAgeMs;
    }
    if (b.fetchOnStart !== undefined) e.fetchOnStart = !!b.fetchOnStart;
    // Editing an automatic environment's identity, repo, setup or variables promotes it to a user-owned environment.
    if (
      e.auto &&
      (b.name !== undefined || b.repo !== undefined || b.setup !== undefined || b.env !== undefined || b.setEnv !== undefined || b.removeEnv !== undefined)
    ) {
      delete e.auto;
      delete e.requiresAuth;
    }
    e.updatedAt = Date.now();
  }

  // ---------- builds ----------

  /** Start a build, or answer the one that is running. */
  startBuild(e: Env, reason: EnvironmentBuildReason): Build {
    const running = this.active.get(e.id);
    if (running) return running;
    const b: Build = {
      id: newId("eb"),
      environmentId: e.id,
      status: "queued",
      reason,
      startedAt: Date.now(),
      finishedAt: null,
      error: null,
      head: null,
      specHash: specHash(e),
    };
    this.active.set(e.id, b);
    this.saveBuild(b);
    this.ctx.waitUntil(this.runBuild(b, structuredClone(e))); // the build outlives its request: stay in memory for it
    return b;
  }

  /** On a thread start: build when there is no snapshot or it is stale, unless that just failed. */
  autoBuild(e: Env) {
    if (!e.repo.url) return;
    if (this.active.has(e.id)) return;
    const stale = this.staleness(e);
    if (e.snapshot && !stale) return;
    const last = this.latest(e.id);
    if (last?.status === "failed" && last.specHash === specHash(e) && Date.now() - last.startedAt < FAILED_RETRY_MS) return;
    this.startBuild(e, e.snapshot ? stale! : "first-use");
  }

  private step(b: Build, status: EnvironmentBuildStatus, line?: string) {
    const cur = this.get(b.environmentId);
    if (!cur) return;
    b.status = status;
    if (status === "ready" || status === "failed") b.finishedAt = Date.now();
    this.saveBuild(b);
    this.log(b, `[build] ${line ?? status}\n`);
    const body: EnvironmentBuildNotice = { environmentId: b.environmentId, buildId: b.id, status };
    // Only the environment's team hears about its builds.
    this.ctx.broadcast({ op: "ext", ns: ENV_NS, type: "build", body }, cur.teamId ?? null);
  }

  private async runBuild(b: Build, e: Env) {
    const { ctx } = this;
    const { control } = ctx;
    let machineId: string | null = null;
    try {
      if (this.stopped) return;
      await Promise.resolve(); // let startBuild's caller see the queued build first
      if (this.stopped) return;
      this.step(b, "booting", `booting a ${e.size} machine`);
      // Automatic background snapshot builds run under SPARE_TEAM so they never count against customer
      // plan caps/billing, never appear in GET /v1/machines, and cannot mint arbitrary team GitHub tokens.
      const buildTeamId = e.auto ? SPARE_TEAM : e.teamId;
      const m = await control.createMachine({ size: e.size, name: `env-build-${e.name}`, teamId: buildTeamId, environmentId: e.id });
      machineId = m.id;
      if (this.stopped) return;
      control.updateMachine(m.id, { keep: true });
      await withTimeout(
        control.waitLink(m.id),
        Number(ctx.env.CLOUD_TS_ENV_BOOT_TIMEOUT_MS ?? DEFAULT_BOOT_TIMEOUT_MS),
        "machine boot",
        this.stopController.signal,
      );
      if (this.stopped) return;

      this.step(b, "cloning", `cloning ${e.repo.owner ? `${e.repo.owner}/` : ""}${e.repo.name}${e.repo.ref ? ` @ ${e.repo.ref}` : ""}`);
      // Automatic snapshots are shared across the team and only use team-level credentials (never a single user's).
      const cred = e.auto
        ? await gitCredential(ctx, { url: e.repo.url, teamId: e.teamId, userId: null }, null)
        : await gitCredential(ctx, { url: e.repo.url, teamId: e.teamId, userId: e.createdBy }, e.gitToken);
      const res = await ensureOnMachine(ctx, m.id, e.repo, { cred });
      if (this.stopped) return;
      b.head = res.head;
      this.log(b, `[build] ${res.dir} at ${res.head} (${res.ms} ms)\n`);

      if (e.setup.trim()) {
        this.step(b, "setup", "running the setup script");
        const timeoutMs = Number(ctx.env.CLOUD_TS_ENV_SETUP_TIMEOUT_MS ?? DEFAULT_SETUP_TIMEOUT_MS);
        const r = await runOnMachine(ctx, m.id, { script: e.setup, cwd: res.cwd, env: this.sessionEnv(e, e.gitToken), timeoutMs }, (d) => this.log(b, d));
        if (this.stopped) return;
        if (r.timedOut) throw new Error(`setup timed out after ${timeoutMs} ms`);
        if (r.code !== 0) throw new Error(`setup exited with code ${r.code}`);
        this.log(b, `[build] setup done (${r.ms} ms)\n`);
      } else if (e.auto) {
        this.step(b, "setup", "warming repository dependencies");
        const timeoutMs = Number(ctx.env.CLOUD_TS_AUTO_SETUP_TIMEOUT_MS ?? DEFAULT_AUTO_SETUP_TIMEOUT_MS);
        const autoScript = ctx.env.CLOUD_TS_AUTO_SETUP_SCRIPT ?? AUTO_SETUP_SCRIPT;
        const r = await runOnMachine(
          ctx,
          m.id,
          { script: autoScript, cwd: res.cwd, env: this.sessionEnv(e, null), timeoutMs, isolated: true },
          (d) => this.log(b, d),
        );
        if (this.stopped) return;
        if (r.timedOut) this.log(b, `[build] auto-setup timed out after ${timeoutMs} ms; snapshotting checkout\n`);
        else if (r.code !== 0) this.log(b, `[build] auto-setup exited with code ${r.code}; snapshotting checkout\n`);
        else this.log(b, `[build] auto-setup done (${r.ms} ms)\n`);
        // Revert any accidental tracked-file edits (e.g. lockfiles) while preserving untracked caches like node_modules.
        await runOnMachine(ctx, m.id, { script: "git checkout -- . >/dev/null 2>&1 || true", cwd: res.cwd, timeoutMs: 30_000, isolated: true }, () => {}).catch(() => {});
      }

      if (this.stopped) return;
      this.step(b, "snapshotting");
      const { snapshotId } = await snapshotMachine(ctx, m.id);
      if (this.stopped) {
        await this.deleteSnapshot(snapshotId);
        return;
      }
      const cur = this.get(e.id);
      if (!cur) {
        await this.deleteSnapshot(snapshotId);
        return;
      }
      const old = cur.snapshot;
      cur.snapshot = { id: snapshotId, specHash: b.specHash, builtAt: Date.now(), head: res.head, buildId: b.id };
      if (cur.auto) {
        if (cred) cur.requiresAuth = true;
        else delete cur.requiresAuth;
      }
      this.save(cur);
      if (old) this.ctx.waitUntil(this.deleteSnapshot(old.id));
      this.step(b, "ready");
    } catch (err) {
      if (this.stopped) return;
      b.error = (err as Error).message;
      this.step(b, "failed", `failed: ${b.error}`);
    } finally {
      if (this.active.get(e.id) === b) this.active.delete(e.id);
      this.logChars.delete(b.id);
      if (machineId) {
        if (this.stopped) {
          // Avoid SQLite writes and refillPool() after shutdown: destroy the provider VM directly if present.
          const m = control.machines.get(machineId);
          if (m?.providerId) await ctx.driver.destroy(m.providerId).catch(() => {});
        } else {
          await control.deleteMachine(machineId).catch(() => {});
        }
      }
      if (!this.stopped) {
        const cur = this.get(e.id);
        // The definition changed while this build ran: its snapshot is already stale.
        if (cur && b.status === "ready" && specHash(cur) !== b.specHash) this.startBuild(cur, "spec");
        this.ctx.waitUntil(this.refillSpares(e.id));
      }
    }
  }

  private async deleteSnapshot(id: string) {
    await this.ctx.driver.deleteSnapshot?.(id).catch(() => {});
  }

  // ---------- machines from the snapshot ----------

  private async bootFromSnapshot(
    e: Env,
    snapshotId: string,
    o: { size: MachineSize; teamId: string | null; ownerId: string | null; kind: string },
  ): Promise<MachineInfo> {
    const { control } = this.ctx;
    const name = `env-${e.name}-${o.kind}${newId("").slice(1, 7)}`;
    try {
      return control.machineInfo(
        await control.createMachine({ size: o.size, snapshot: snapshotId, teamId: o.teamId, ownerId: o.ownerId, environmentId: e.id, name }),
      );
    } catch (err) {
      // The driver refused before a provider machine existed: forget the half-made record.
      for (const m of [...control.machines.values()]) {
        if (m.name !== name || m.providerId) continue;
        control.updateMachine(m.id, { state: "deleted" });
        control.machines.delete(m.id);
      }
      throw err;
    }
  }

  /** Bring the spare machines of an environment to its `spares` count, on its current snapshot. */
  refillSpares(envId: string): Promise<void> {
    const run = (this.refills.get(envId) ?? Promise.resolve()).then(() => this.doRefill(envId).catch(() => {}));
    this.refills.set(envId, run);
    void run.then(() => {
      if (this.refills.get(envId) === run) this.refills.delete(envId);
    });
    return run;
  }

  private async doRefill(envId: string) {
    const { sql, control } = this.ctx;
    const e = this.get(envId);
    const snap = e?.snapshot?.id;
    let have = 0;
    for (const r of sql.all<{ machine_id: string; snapshot_id: string }>("SELECT machine_id, snapshot_id FROM env_spares WHERE env_id = ?", envId)) {
      const m = control.getMachine(r.machine_id);
      if (m && e && r.snapshot_id === snap && have < e.spares) {
        have++;
        continue;
      }
      sql.run("DELETE FROM env_spares WHERE machine_id = ?", r.machine_id);
      if (m) await control.deleteMachine(r.machine_id).catch(() => {});
    }
    if (!e || !snap) return;
    for (; have < e.spares; have++) {
      // A snapshot that will not boot is dealt with by the next thread start.
      const m = await this.bootFromSnapshot(e, snap, { size: e.size, teamId: e.teamId, ownerId: null, kind: "spare-" });
      control.updateMachine(m.id, { keep: true });
      sql.run("INSERT OR REPLACE INTO env_spares (machine_id, env_id, snapshot_id) VALUES (?, ?, ?)", m.id, envId, snap);
    }
  }

  private claimSpare(e: Env, snapshotId: string, size: MachineSize, teamId: string | null): string | null {
    const { sql, control } = this.ctx;
    if (size !== e.size) return null;
    for (const r of sql.all<{ machine_id: string }>("SELECT machine_id FROM env_spares WHERE env_id = ? AND snapshot_id = ?", e.id, snapshotId)) {
      const m = control.getMachine(r.machine_id);
      if (!m || m.state !== "ready" || !control.isLinked(m.id)) continue;
      sql.run("DELETE FROM env_spares WHERE machine_id = ?", m.id);
      control.updateMachine(m.id, { keep: false, name: `env-${e.name}-${m.id.slice(2, 8)}`, teamId, lastActiveAt: Date.now() });
      this.ctx.waitUntil(this.refillSpares(e.id));
      return m.id;
    }
    return null;
  }

  /** The machine for a new thread of this environment, or null to use the usual placement. */
  async place(req: RepoThreadRequest, p: Principal | null): Promise<{ machineId: string } | null> {
    if (req.environmentId) {
      const e = this.find(req.environmentId, p);
      if (!e) throw new Error(`no environment ${req.environmentId}`);
      this.autoBuild(e);
      if (req.machineId) return null; // the caller chose a machine; it is set up there
      return this.placeFromEnv(e, req, p, false);
    }
    if (req.machineId || !req.repo || req.gitToken || !this.autoSnapshotsOn()) return null;
    let repo: ResolvedRepo;
    try {
      repo = resolveRepo(req.repo, this.ctx.env);
    } catch {
      return null;
    }
    if (!REPO_URL_OK.test(repo.url) || hasUrlCredentials(repo.url)) return null;
    const teamId = p?.teamId ?? null;
    const e = this.matchAutoEnv(repo, teamId);
    if (!e) return null;
    if (e.requiresAuth) {
      const teamCred = await gitCredential(this.ctx, { url: e.repo.url, teamId, userId: null });
      if (!teamCred) return null;
    }
    this.autoBuild(e);
    return this.placeFromEnv(e, req, p, true);
  }

  private rememberAutoPlaced(machineId: string, envId: string) {
    const now = Date.now();
    if (this.autoPlaced.size >= 256) {
      for (const [id, entry] of this.autoPlaced) {
        if (!this.ctx.control.getMachine(id) || now - entry.placedAt > DEFAULT_BOOT_TIMEOUT_MS) this.autoPlaced.delete(id);
      }
      while (this.autoPlaced.size >= 256) {
        const oldest = this.autoPlaced.keys().next().value;
        if (!oldest) break;
        this.autoPlaced.delete(oldest);
      }
    }
    this.autoPlaced.set(machineId, { envId, placedAt: now });
  }

  private async placeFromEnv(e: Env, req: RepoThreadRequest, p: Principal | null, auto: boolean): Promise<{ machineId: string } | null> {
    const teamId = p?.teamId ?? e.teamId;
    const ownerId = p?.userId ?? null;
    for (let attempt = 0; attempt < 2; attempt++) {
      const cur = this.get(e.id);
      const snap = cur?.snapshot;
      if (!cur || !snap) return null;
      const size = req.size ?? (auto ? "sm" : cur.size);
      const spare = this.claimSpare(cur, snap.id, size, teamId);
      if (spare) {
        if (auto) this.rememberAutoPlaced(spare, cur.id);
        return { machineId: spare };
      }
      try {
        const machine = await this.bootFromSnapshot(cur, snap.id, { size, teamId, ownerId, kind: "" });
        if (auto) this.rememberAutoPlaced(machine.id, cur.id);
        return { machineId: machine.id };
      } catch (err) {
        // Admission/plan/cap refusals (and 4xx client errors) are not a broken snapshot: surface them as-is.
        if (err instanceof Refused) throw err;
        const status = (err as { status?: unknown } | null)?.status;
        if (typeof status === "number" && status >= 400 && status < 500 && status !== 404 && status !== 410) throw err;
        // The snapshot will not boot. If it is still the current one, drop it and rebuild; if a
        // build replaced it meanwhile, try the new one.
        const now = this.get(e.id);
        if (now?.snapshot?.id !== snap.id) continue;
        now.snapshot = null;
        this.save(now);
        this.startBuild(now, "lost");
        return null;
      }
    }
    return null;
  }

  /** After a plain repo clone succeeds, create and build a background snapshot automatically if none exists yet. */
  onRepoReady(ev: RepoReadyEvent) {
    if (this.stopped || !this.autoSnapshotsOn()) return;
    if (ev.req.environmentId || ev.req.gitToken) return;
    if (!REPO_URL_OK.test(ev.repo.url) || hasUrlCredentials(ev.repo.url)) return;
    const teamId = ev.thread.teamId ?? null;
    const existing = this.matchAutoEnv(ev.repo, teamId);
    if (existing) {
      this.autoBuild(existing);
      return;
    }
    const createAuto = () => {
      if (this.stopped) return;
      const again = this.matchAutoEnv(ev.repo, teamId);
      if (again) {
        this.autoBuild(again);
        return;
      }
      const baseName = ev.repo.owner && ev.repo.name ? `${ev.repo.owner}/${ev.repo.name}` : ev.repo.name || "repo";
      const taken = new Set(
        this.ctx.sql
          .all<{ json: string }>("SELECT json FROM env_environments")
          .map((r) => JSON.parse(r.json) as Env)
          .filter((row) => (row.teamId ?? null) === teamId)
          .map((row) => row.name),
      );
      let name = `${baseName} (auto)`;
      for (let i = 2; taken.has(name); i++) name = `${baseName} (auto ${i})`;
      const now = Date.now();
      const created: Env = {
        id: newId("env"),
        name,
        teamId,
        createdBy: ev.thread.createdBy ?? null,
        // Omit ref so every branch/tag/commit of the repository shares one warm snapshot of the default branch.
        repo: { url: ev.repo.url, owner: ev.repo.owner, name: ev.repo.name },
        setup: "",
        env: {},
        gitToken: null,
        // Always build automatic snapshots at the base size ("sm") so larger threads grow cleanly without shrinking issues.
        size: "sm",
        spares: 0,
        maxAgeMs: null,
        fetchOnStart: true,
        auto: true,
        snapshot: null,
        createdAt: now,
        updatedAt: now,
      };
      this.save(created);
      this.startBuild(created, "auto");
    };
    if (!ev.usedCredential) {
      createAuto();
      return;
    }
    // The clone needed credentials (possibly a carried personal GitHub login): only create a team-shared
    // automatic snapshot if team-level credentials can clone the repo without the user's session.
    const key = `${teamId ?? ""}\0${canonicalRepoUrl(ev.repo.url)}`;
    if (this.pendingAutoCreates.has(key)) return;
    this.pendingAutoCreates.add(key);
    this.ctx.waitUntil(
      gitCredential(this.ctx, { url: ev.repo.url, teamId, userId: null })
        .then((teamCred) => {
          if (teamCred) createAuto();
        })
        .catch(() => {})
        .finally(() => this.pendingAutoCreates.delete(key)),
    );
  }

  /** Before the session starts: make sure the repo (and, without a snapshot, the setup) is there. */
  async prepare(thread: ThreadInfo, machine: MachineInfo, req: RepoThreadRequest) {
    if (!req.environmentId) return this.prepareAuto(thread, machine, req);
    const { ctx } = this;
    const p: Principal | null = thread.teamId ? { kind: "user", userId: thread.createdBy ?? "", teamId: thread.teamId, role: "member" } : null;
    const e = this.find(req.environmentId, p);
    if (!e) throw new Error(`no environment ${req.environmentId}`);
    ctx.sql.run("INSERT OR REPLACE INTO env_threads (thread_id, env_id) VALUES (?, ?)", thread.id, e.id);
    const hash = specHash(e);
    const token = req.gitToken ?? e.gitToken;
    const env = this.sessionEnv(e, token);
    if (!e.repo.url) {
      if (e.setup.trim()) await this.setupOnce(e, hash, machine.id, ".", env);
      return { env: Object.keys(env).length ? env : undefined };
    }
    const fromSnapshot = machine.environmentId === e.id;
    const repo: ResolvedRepo = { ...e.repo, ref: req.repo?.ref ?? e.repo.ref };
    const cred = await gitCredential(ctx, { url: repo.url, teamId: thread.teamId ?? null, userId: thread.createdBy ?? null, sessionId: thread.sessionId }, token);
    const noteId = `env-${thread.id}`;
    const title = `Environment ${e.name}`;
    note(ctx, thread.id, noteId, title, "running", fromSnapshot ? "from its snapshot" : "setting up on this machine");
    let res: RepoEnsureResult;
    try {
      // From a current snapshot nothing is fetched: the start stays fast. A stale one is updated.
      res = await ensureOnMachine(ctx, machine.id, repo, { cred, update: fromSnapshot && (!!this.staleness(e) || e.fetchOnStart) });
      if (!fromSnapshot) await this.setupOnce(e, hash, machine.id, res.cwd, env);
    } catch (err) {
      note(ctx, thread.id, noteId, title, "failed", (err as Error).message);
      throw err;
    }
    note(ctx, thread.id, noteId, title, "done", `${res.dir} at ${res.head.slice(0, 12)}${res.warning ? ` (${res.warning})` : ""}`);
    ctx.control.updateThread(thread.id, { repo: threadRepo(repo, res) });
    return { cwd: res.cwd, env: Object.keys(env).length ? env : undefined };
  }

  /** Prepare a plain repo thread whose machine was placed automatically from a repository snapshot. */
  private async prepareAuto(thread: ThreadInfo, machine: MachineInfo, req: RepoThreadRequest) {
    const placed = this.autoPlaced.get(machine.id);
    if (!placed || req.machineId || !req.repo) return undefined;
    this.autoPlaced.delete(machine.id);
    const e = this.get(placed.envId);
    if (!e) return undefined;
    const { ctx } = this;
    const reqRepo = resolveRepo(req.repo, ctx.env);
    // Keep the snapshot's canonical repo URL/dir while honoring the request's ref.
    const repo: ResolvedRepo = { ...e.repo, ref: reqRepo.ref };
    const cred = await gitCredential(
      ctx,
      { url: repo.url, teamId: thread.teamId ?? null, userId: thread.createdBy ?? null, sessionId: thread.sessionId, req, machineId: machine.id },
      req.gitToken,
    );
    const label = `${repo.owner ? `${repo.owner}/` : ""}${repo.name}${repo.ref ? ` @ ${repo.ref}` : ""}`;
    const noteId = `repo-${thread.id}`;
    const title = `Use ${label}`;
    note(ctx, thread.id, noteId, title, "running", "from automatic snapshot");
    let res: RepoEnsureResult;
    try {
      res = await ensureOnMachine(ctx, machine.id, repo, { cred, update: true, strictUpdate: true });
    } catch (err) {
      const why = err instanceof Refused ? publicGitText(err.message) : cloneFailureText(repo, (err as Error).message, { credential: !!cred });
      note(ctx, thread.id, noteId, title, "failed", why);
      // Destroy the newly booted snapshot VM so a caller whose access was revoked cannot exec into a stale checkout.
      ctx.control.updateThread(thread.id, { machineId: null });
      await ctx.control.deleteMachine(machine.id).catch(() => {});
      if (err instanceof Refused) throw err;
      throw new Refused("cloud_start_failed", why, { retryable: true, reason: "repo_clone_failed", repo: label }, 502);
    }
    markThreadRepoPrepared(ctx, thread.id);
    note(ctx, thread.id, noteId, title, "done", `${res.dir} at ${res.head.slice(0, 12)}`);
    ctx.control.updateThread(thread.id, { repo: threadRepo(repo, res) });
    return { cwd: res.cwd, env: req.gitToken ? { GIT_TOKEN: req.gitToken } : undefined };
  }

  /** Run the setup script once per machine and definition (threads that share a machine wait). */
  private setupOnce(e: Env, hash: string, machineId: string, cwd: string, env: Record<string, string>): Promise<void> {
    const key = `${machineId}:${e.id}`;
    const run = (this.setups.get(key) ?? Promise.resolve())
      .catch(() => {})
      .then(async () => {
        const { ctx } = this;
        const done = ctx.sql.get<{ spec_hash: string }>("SELECT spec_hash FROM env_prepared WHERE machine_id = ? AND env_id = ?", machineId, e.id);
        if (done?.spec_hash === hash) return;
        if (e.setup.trim()) {
          let tail = "";
          const timeoutMs = Number(ctx.env.CLOUD_TS_ENV_SETUP_TIMEOUT_MS ?? DEFAULT_SETUP_TIMEOUT_MS);
          const r = await runOnMachine(ctx, machineId, { script: e.setup, cwd, env, timeoutMs }, (d) => {
            tail = (tail + d).slice(-2000);
          });
          if (r.code !== 0) {
            const last = tail.trim().split("\n").slice(-5).join("\n");
            throw new Error(`environment setup ${r.timedOut ? "timed out" : `exited with code ${r.code}`}${last ? `: ${last}` : ""}`);
          }
        }
        ctx.sql.run("INSERT OR REPLACE INTO env_prepared (machine_id, env_id, spec_hash) VALUES (?, ?, ?)", machineId, e.id, hash);
      });
    this.setups.set(key, run);
    void run
      .catch(() => {})
      .then(() => {
        if (this.setups.get(key) === run) this.setups.delete(key);
      });
    return run;
  }

  /** The environment's env for a thread that moves to another folder. */
  envForThread(thread: ThreadInfo): Record<string, string> | undefined {
    const r = this.ctx.sql.get<{ env_id: string }>("SELECT env_id FROM env_threads WHERE thread_id = ?", thread.id);
    const e = r && this.get(r.env_id);
    return e ? this.sessionEnv(e, e.gitToken) : undefined;
  }

  async remove(e: Env) {
    const { sql } = this.ctx;
    sql.transaction(() => {
      sql.run("DELETE FROM env_environments WHERE id = ?", e.id);
      sql.run("DELETE FROM env_builds WHERE env_id = ?", e.id);
      sql.run("DELETE FROM env_prepared WHERE env_id = ?", e.id);
      sql.run("DELETE FROM env_threads WHERE env_id = ?", e.id);
    });
    if (e.snapshot) await this.deleteSnapshot(e.snapshot.id);
    await this.refillSpares(e.id); // no environment any more: this removes its spares
  }
}

const instances = new WeakMap<FeatureCtx, Envs>();
function of(ctx: FeatureCtx): Envs {
  let v = instances.get(ctx);
  if (!v) instances.set(ctx, (v = new Envs(ctx)));
  return v;
}

sessionEnvHooks.push((thread, ctx) => instances.get(ctx)?.envForThread(thread));
repoReadyHooks.push((ev, ctx) => instances.get(ctx)?.onRepoReady(ev));

function routes(ctx: FeatureCtx): Routes {
  const envs = of(ctx);
  const found = (id: string, p: Principal | null) => {
    const e = envs.get(id);
    return e && visibleTo(p, e.teamId) ? e : undefined;
  };
  const bad = (e: unknown) => {
    if (e instanceof BadRequest) return json({ error: e.message }, 400);
    throw e;
  };
  return {
    "GET /v1/environments": (_r, rc) => json({ environments: envs.list(rc.principal).map((e) => envs.info(e)) }),

    "POST /v1/environments": async (req, rc) => {
      const b = (await req.json().catch(() => ({}))) as EnvironmentCreateRequest;
      const now = Date.now();
      const e: Env = {
        id: newId("env"),
        name: "",
        teamId: rc.principal?.teamId ?? null,
        createdBy: rc.principal?.userId ?? null,
        repo: { url: "", owner: "", name: "" },
        setup: "",
        env: {},
        gitToken: null,
        size: "sm",
        spares: 0,
        maxAgeMs: null,
        fetchOnStart: false,
        snapshot: null,
        createdAt: now,
        updatedAt: now,
      };
      try {
        if (b.name === undefined) throw new BadRequest("name is required");
        envs.apply(e, b, rc.principal);
      } catch (err) {
        return bad(err);
      }
      envs.save(e);
      if (b.build !== false && e.repo.url) envs.startBuild(e, "create");
      return json({ environment: envs.info(e) });
    },

    "GET /v1/environments/:id": (req, rc) => {
      const e = found(req.params.id!, rc.principal);
      return e ? json({ environment: envs.info(e) }) : json({ error: "not found" }, 404);
    },

    "PATCH /v1/environments/:id": async (req, rc) => {
      const e = found(req.params.id!, rc.principal);
      if (!e) return json({ error: "not found" }, 404);
      const b = (await req.json().catch(() => ({}))) as EnvironmentUpdateRequest;
      const before = specHash(e);
      try {
        envs.apply(e, b, rc.principal);
      } catch (err) {
        return bad(err);
      }
      envs.save(e);
      // A changed definition makes the snapshot stale: rebuild now. A build that is already
      // running finishes first; its snapshot is stale too, so another follows it.
      if (b.build !== false && e.repo.url && specHash(e) !== before) envs.startBuild(e, "spec");
      ctx.waitUntil(envs.refillSpares(e.id));
      return json({ environment: envs.info(e) });
    },

    "DELETE /v1/environments/:id": async (req, rc) => {
      const e = found(req.params.id!, rc.principal);
      if (!e) return json({ error: "not found" }, 404);
      await envs.remove(e);
      return json({ ok: true });
    },

    "POST /v1/environments/:id/build": (req, rc) => {
      const e = found(req.params.id!, rc.principal);
      if (!e) return json({ error: "not found" }, 404);
      const b = envs.startBuild(e, "rebuild");
      return json({ build: envs.buildInfo(b, 0) });
    },

    "GET /v1/environments/:id/builds": (req, rc) => {
      const e = found(req.params.id!, rc.principal);
      return e ? json({ builds: envs.builds(e.id) }) : json({ error: "not found" }, 404);
    },

    "GET /v1/environments/:id/builds/:buildId": (req, rc) => {
      const e = found(req.params.id!, rc.principal);
      const r = e && envs.buildWithLog(e.id, req.params.buildId!, Number(rc.url.searchParams.get("since") ?? 0) || 0);
      return r ? json(r) : json({ error: "not found" }, 404);
    },
  };
}

export const environments: Feature = {
  name: "environments",
  init: (ctx) => of(ctx).recover(),
  shutdown: (ctx) => of(ctx).shutdown(),
  routes,
  placeThread: async (req, principal, ctx) => {
    const r = req as RepoThreadRequest;
    return r.environmentId || r.repo ? of(ctx).place(r, principal) : null;
  },
  beforeSessionStart: async ({ thread, machine, req }, ctx) => {
    const r = req as RepoThreadRequest;
    return r.environmentId || r.repo ? of(ctx).prepare(thread, machine, r) : undefined;
  },
};
