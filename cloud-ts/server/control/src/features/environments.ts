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
import { type Sealed, sealed } from "../seal.ts";
import { type ResolvedRepo, ensureOnMachine, gitCredential, note, resolveRepo, runOnMachine, sessionEnvHooks, threadRepo } from "./repos.ts";
import { snapshotMachine } from "./snapshot-hooks.ts";
import type { Feature, FeatureCtx, Routes } from "./types.ts";

// Environments: a named repo + setup script (+ env vars). A build boots a machine, clones the
// repo, runs the setup script and snapshots the machine. A new thread that names the environment
// boots from that snapshot (`placeThread`), or claims a spare machine already booted from it, so
// the repo and its dependencies are there before the agent starts.
//
// Stale snapshots: a snapshot remembers the definition it was built from. When the definition
// changes, or the snapshot is older than its max age, threads still boot from it (and fetch the
// repo first) while a rebuild runs in the background. A snapshot that will not boot is dropped
// and rebuilt; until a snapshot exists, a thread sets the environment up on its own machine.

const json = (v: unknown, status = 200) => Response.json(v, { status });

const DEFAULT_MAX_AGE_MS = 7 * 24 * 3600_000;
const DEFAULT_BOOT_TIMEOUT_MS = 10 * 60_000;
const DEFAULT_SETUP_TIMEOUT_MS = 30 * 60_000;
/** A failed build of an unchanged definition is not started again by thread starts this soon. */
const FAILED_RETRY_MS = 60 * 60_000;
const MAX_LOG_CHARS = 2_000_000;
const MAX_SPARES = 5;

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
  snapshot: Snapshot | null;
  createdAt: number;
  updatedAt: number;
};
type Build = Omit<EnvironmentBuild, "logBytes"> & { specHash: string };

class BadRequest extends Error {}

// Shell/runtime and cmux-internal variables that must never be overridden by an environment record
// (mirrors cmux-platform src/server/environments/Secrets.ts).
const UNSAFE_ENV_NAMES = new Set([
  "PATH", "HOME", "SHELL", "ZDOTDIR", "GCONV_PATH", "GIT_SSH_COMMAND", "GIT_SSH", "GIT_EXEC_PATH",
  "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "IFS", "PROMPT_COMMAND", "PS4", "NODE_OPTIONS", "NODE_PATH",
  "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONWARNINGS", "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS",
  "JDK_JAVA_OPTIONS", "RUBYOPT", "RUBYLIB", "PERL5OPT", "PERL5LIB", "PERL5DB",
]);
const UNSAFE_ENV_PREFIX = /^(LD_|DYLD_|BASH_FUNC_|GIT_CONFIG_|CMUX_|ACPMUX_)/;
const SECRET_ENV_SUFFIX = /(^|_)(API_KEY|APIKEY|TOKEN|SECRET|SECRET_KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD)$/i;
const SECRET_EXACT_WORDS = new Set(["KEY", "KEYS", "PASS", "PRIVATE", "AUTH", "DSN", "COOKIE", "COOKIES", "SESSION", "SIGNING", "SALT", "CERT", "CERTS"]);
const SECRET_PREFIX_WORDS = ["APIKEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL"];
const SECRET_URL_MARKERS = ["DATABASE", "DB", "POSTGRES", "MYSQL", "REDIS", "MONGO", "AMQP"];

function looksSecretEnvName(name: string): boolean {
  const upper = name.toUpperCase();
  if (SECRET_ENV_SUFFIX.test(upper)) return true;
  if (upper.split("_").some((word) => SECRET_EXACT_WORDS.has(word) || SECRET_PREFIX_WORDS.some((prefix) => word.startsWith(prefix)))) return true;
  return upper.endsWith("_URL") && SECRET_URL_MARKERS.some((marker) => upper.includes(marker));
}

function assertPlainEnvEntry(field: "env" | "setEnv", k: string, v: unknown): asserts v is string {
  if (!/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(k) || typeof v !== "string") throw new BadRequest(`${field}.${k} must be a string with a valid name`);
  if (UNSAFE_ENV_NAMES.has(k) || UNSAFE_ENV_PREFIX.test(k)) throw new BadRequest(`${field}.${k} is reserved`);
  if (looksSecretEnvName(k)) throw new BadRequest(`${field}.${k} looks like a secret; store secrets in the vault instead of plain environment variables`);
}

function fnv(s: string, seed: number) {
  let h = seed;
  for (let i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 16777619);
  return (h >>> 0).toString(16).padStart(8, "0");
}

/** Everything a snapshot depends on. The git token and the spare count are not part of it. */
function specHash(e: Env) {
  const s = JSON.stringify([e.repo.url, e.repo.ref ?? null, e.setup, Object.entries(e.env).sort(([a], [b]) => (a < b ? -1 : 1)), e.size]);
  return fnv(s, 2166136261) + fnv(s, 0x9747b28c);
}

function withTimeout<T>(p: Promise<T>, ms: number, what: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${what} timed out after ${ms} ms`)), ms);
    p.then(
      (v) => {
        clearTimeout(timer);
        resolve(v);
      },
      (e) => {
        clearTimeout(timer);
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
  /** machineId -> the snapshot it booted from, until its first thread is prepared. */
  private bootedFrom = new Map<string, string>();
  /**
   * Environment git tokens live in memory only (or AES-256-GCM sealed when CLOUD_TS_SEAL_KEY is set).
   * They are NEVER written to plain SQLite (`env_environments.json` always stores `gitToken: null`).
   */
  private gitTokens = new Map<string, string>();
  private tokenStore: Sealed<string>;
  /**
   * Environment variable values live in memory (or AES-256-GCM sealed when CLOUD_TS_SEAL_KEY is set).
   * They are NEVER written to plain SQLite (`env_environments.json` always stores `env: {}`).
   */
  private envVars = new Map<string, Record<string, string>>();
  private envStore: Sealed<Record<string, string>>;

  constructor(private readonly ctx: FeatureCtx) {
    ctx.sql.exec(`
      CREATE TABLE IF NOT EXISTS env_environments (id TEXT PRIMARY KEY, team_id TEXT, name TEXT NOT NULL, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS env_builds (id TEXT PRIMARY KEY, env_id TEXT NOT NULL, started_at INTEGER NOT NULL, json TEXT NOT NULL, log TEXT NOT NULL DEFAULT '');
      CREATE INDEX IF NOT EXISTS env_builds_env ON env_builds (env_id, started_at);
      CREATE TABLE IF NOT EXISTS env_spares (machine_id TEXT PRIMARY KEY, env_id TEXT NOT NULL, snapshot_id TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS env_prepared (machine_id TEXT NOT NULL, env_id TEXT NOT NULL, spec_hash TEXT NOT NULL, PRIMARY KEY (machine_id, env_id));
      CREATE TABLE IF NOT EXISTS env_threads (thread_id TEXT PRIMARY KEY, env_id TEXT NOT NULL);
    `);
    this.tokenStore = sealed<string>(ctx, "env.gitTokens");
    this.envStore = sealed<Record<string, string>>(ctx, "env.vars");
  }

  /** After a restart: load sealed env/tokens, scrub any legacy plaintext rows, mark interrupted builds failed, and drop orphan spares. */
  async recover() {
    const { sql, control } = this.ctx;
    if (this.tokenStore.on) {
      for (const [id, tok] of await this.tokenStore.load()) this.gitTokens.set(id, tok);
    }
    if (this.envStore.on) {
      for (const [id, vars] of await this.envStore.load()) this.envVars.set(id, vars);
    }
    for (const r of sql.all<{ id: string; json: string }>("SELECT id, json FROM env_environments")) {
      const stored = JSON.parse(r.json) as Env;
      const hasLegacyEnv = stored.env && Object.keys(stored.env).length > 0;
      const hasLegacyToken = !!stored.gitToken;
      if (hasLegacyEnv || hasLegacyToken) {
        if (hasLegacyToken && stored.gitToken) {
          this.gitTokens.set(r.id, stored.gitToken);
          this.tokenStore.put(r.id, stored.gitToken);
        }
        if (hasLegacyEnv) {
          const envCopy = { ...stored.env };
          this.envVars.set(r.id, envCopy);
          this.envStore.put(r.id, envCopy);
        }
        const scrubbed: Env = { ...stored, env: {}, gitToken: null };
        sql.run("UPDATE env_environments SET json = ? WHERE id = ?", JSON.stringify(scrubbed), r.id);
      }
    }
    for (const r of sql.all<{ json: string }>("SELECT json FROM env_builds")) {
      const b = JSON.parse(r.json) as Build;
      if (b.status === "ready" || b.status === "failed") continue;
      this.saveBuild({ ...b, status: "failed", error: "interrupted by a control plane restart", finishedAt: Date.now() });
    }
    for (const r of sql.all<{ machine_id: string }>("SELECT machine_id FROM env_spares"))
      if (!control.getMachine(r.machine_id)) sql.run("DELETE FROM env_spares WHERE machine_id = ?", r.machine_id);
  }

  // ---------- records ----------

  private hydrate(raw: Env): Env {
    const gitToken = this.gitTokens.get(raw.id) ?? null;
    const env = { ...(this.envVars.get(raw.id) ?? {}) };
    return { ...raw, env, gitToken };
  }

  get(id: string): Env | undefined {
    const r = this.ctx.sql.get<{ json: string }>("SELECT json FROM env_environments WHERE id = ?", id);
    return r && this.hydrate(JSON.parse(r.json) as Env);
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
      .map((r) => this.hydrate(JSON.parse(r.json) as Env))
      .filter((e) => visibleTo(p, e.teamId))
      .sort((a, b) => a.createdAt - b.createdAt);
  }

  save(e: Env) {
    if (e.gitToken) {
      this.gitTokens.set(e.id, e.gitToken);
      this.tokenStore.put(e.id, e.gitToken);
    } else {
      this.gitTokens.delete(e.id);
      this.tokenStore.del(e.id);
    }
    const envCopy = { ...e.env };
    if (Object.keys(envCopy).length > 0) {
      this.envVars.set(e.id, envCopy);
      this.envStore.put(e.id, envCopy);
    } else {
      this.envVars.delete(e.id);
      this.envStore.del(e.id);
    }
    // NEVER store env values or gitToken in plain SQLite.
    const safe: Env = { ...e, env: {}, gitToken: null };
    this.ctx.sql.run("INSERT OR REPLACE INTO env_environments (id, team_id, name, json) VALUES (?, ?, ?, ?)", e.id, e.teamId, e.name, JSON.stringify(safe));
  }

  private saveBuild(b: Build) {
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
      status: e.snapshot ? (stale ? "stale" : "ready") : this.active.has(e.id) ? "building" : last?.status === "failed" ? "failed" : "none",
      staleReason: stale,
      snapshot: e.snapshot && { builtAt: e.snapshot.builtAt, head: e.snapshot.head, buildId: e.snapshot.buildId },
      build: last ? this.buildInfo(last, row && row.build.id === last.id ? row.logBytes : 0) : null,
      createdAt: e.createdAt,
      updatedAt: e.updatedAt,
    };
  }

  /** The env a session of this environment gets (also the setup script's). Never leaks GIT_TOKEN into long-lived session env. */
  sessionEnv(e: Env): Record<string, string> {
    return { ...e.env };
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
      for (const [k, v] of Object.entries(b.env)) assertPlainEnvEntry("env", k, v);
      e.env = { ...b.env };
    }
    if (b.setEnv !== undefined) {
      if (!b.setEnv || typeof b.setEnv !== "object" || Array.isArray(b.setEnv)) throw new BadRequest("setEnv must be an object of strings");
      for (const [k, v] of Object.entries(b.setEnv)) assertPlainEnvEntry("setEnv", k, v);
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
    b.status = status;
    if (status === "ready" || status === "failed") b.finishedAt = Date.now();
    this.saveBuild(b);
    this.log(b, `[build] ${line ?? status}\n`);
    const body: EnvironmentBuildNotice = { environmentId: b.environmentId, buildId: b.id, status };
    // Only the environment's team hears about its builds.
    this.ctx.broadcast({ op: "ext", ns: ENV_NS, type: "build", body }, this.get(b.environmentId)?.teamId ?? null);
  }

  private async runBuild(b: Build, e: Env) {
    const { ctx } = this;
    const { control } = ctx;
    let machineId: string | null = null;
    try {
      await Promise.resolve(); // let startBuild's caller see the queued build first
      this.step(b, "booting", `booting a ${e.size} machine`);
      const m = await control.createMachine({ size: e.size, name: `env-build-${e.name}`, teamId: e.teamId, environmentId: e.id });
      machineId = m.id;
      control.updateMachine(m.id, { keep: true });
      await withTimeout(control.waitLink(m.id), Number(ctx.env.CLOUD_TS_ENV_BOOT_TIMEOUT_MS ?? DEFAULT_BOOT_TIMEOUT_MS), "machine boot");

      this.step(b, "cloning", `cloning ${e.repo.owner ? `${e.repo.owner}/` : ""}${e.repo.name}${e.repo.ref ? ` @ ${e.repo.ref}` : ""}`);
      const cred = await gitCredential(ctx, { url: e.repo.url, teamId: e.teamId, userId: e.createdBy }, e.gitToken);
      const res = await ensureOnMachine(ctx, m.id, e.repo, { cred });
      b.head = res.head;
      this.log(b, `[build] ${res.dir} at ${res.head} (${res.ms} ms)\n`);

      if (e.setup.trim()) {
        this.step(b, "setup", "running the setup script");
        const timeoutMs = Number(ctx.env.CLOUD_TS_ENV_SETUP_TIMEOUT_MS ?? DEFAULT_SETUP_TIMEOUT_MS);
        const r = await runOnMachine(ctx, m.id, { script: e.setup, cwd: res.cwd, env: this.sessionEnv(e), timeoutMs }, (d) => this.log(b, d));
        if (r.timedOut) throw new Error(`setup timed out after ${timeoutMs} ms`);
        if (r.code !== 0) throw new Error(`setup exited with code ${r.code}`);
        this.log(b, `[build] setup done (${r.ms} ms)\n`);
      }

      this.step(b, "snapshotting");
      const { snapshotId } = await snapshotMachine(ctx, m.id);
      const cur = this.get(e.id);
      if (!cur) {
        await this.deleteSnapshot(snapshotId);
        throw new Error("the environment was deleted");
      }
      const old = cur.snapshot;
      cur.snapshot = { id: snapshotId, specHash: b.specHash, builtAt: Date.now(), head: res.head, buildId: b.id };
      this.save(cur);
      if (old) this.ctx.waitUntil(this.deleteSnapshot(old.id));
      this.step(b, "ready");
    } catch (err) {
      b.error = (err as Error).message;
      this.step(b, "failed", `failed: ${b.error}`);
    } finally {
      this.active.delete(e.id);
      this.logChars.delete(b.id);
      if (machineId) await control.deleteMachine(machineId).catch(() => {});
      const cur = this.get(e.id);
      // The definition changed while this build ran: its snapshot is already stale.
      if (cur && b.status === "ready" && specHash(cur) !== b.specHash) this.startBuild(cur, "spec");
      this.ctx.waitUntil(this.refillSpares(e.id));
    }
  }

  private async deleteSnapshot(id: string) {
    await this.ctx.driver.deleteSnapshot?.(id).catch(() => {});
  }

  // ---------- machines from the snapshot ----------

  private async bootFromSnapshot(e: Env, snapshotId: string, o: { size: MachineSize; teamId: string | null; kind: string }): Promise<MachineInfo> {
    const { control } = this.ctx;
    const name = `env-${e.name}-${o.kind}${newId("").slice(1, 7)}`;
    try {
      return control.machineInfo(await control.createMachine({ size: o.size, snapshot: snapshotId, teamId: o.teamId, environmentId: e.id, name }));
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
      const m = await this.bootFromSnapshot(e, snap, { size: e.size, teamId: e.teamId, kind: "spare-" });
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
    const e = this.find(req.environmentId!, p);
    if (!e) throw new Error(`no environment ${req.environmentId}`);
    this.autoBuild(e);
    if (req.machineId) return null; // the caller chose a machine; it is set up there
    const teamId = p?.teamId ?? e.teamId;
    for (let attempt = 0; attempt < 2; attempt++) {
      const cur = this.get(e.id);
      const snap = cur?.snapshot;
      if (!cur || !snap) return null;
      const size = req.size ?? cur.size;
      const spare = this.claimSpare(cur, snap.id, size, teamId);
      if (spare) {
        this.bootedFrom.set(spare, snap.id);
        return { machineId: spare };
      }
      try {
        const { id } = await this.bootFromSnapshot(cur, snap.id, { size, teamId, kind: "" });
        this.bootedFrom.set(id, snap.id);
        return { machineId: id };
      } catch {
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

  /** Before the session starts: make sure the repo (and, without a snapshot, the setup) is there. */
  async prepare(thread: ThreadInfo, machine: MachineInfo, req: RepoThreadRequest) {
    const { ctx } = this;
    const p: Principal | null = thread.teamId ? { kind: "user", userId: thread.createdBy ?? "", teamId: thread.teamId, role: "member" } : null;
    const e = this.find(req.environmentId!, p);
    if (!e) throw new Error(`no environment ${req.environmentId}`);
    ctx.sql.run("INSERT OR REPLACE INTO env_threads (thread_id, env_id) VALUES (?, ?)", thread.id, e.id);
    const hash = specHash(e);
    const token = req.gitToken ?? e.gitToken;
    const env = this.sessionEnv(e);
    if (!e.repo.url) {
      if (e.setup.trim()) await this.setupOnce(e, hash, machine.id, ".", env);
      return { env: Object.keys(env).length ? env : undefined };
    }
    const fromSnapshot = machine.environmentId === e.id;
    // A build can replace the snapshot while the machine boots from it. The environment is then current, the machine is not.
    const booted = this.bootedFrom.get(machine.id);
    this.bootedFrom.delete(machine.id);
    const replaced = booted !== undefined && booted !== e.snapshot?.id;
    const repo: ResolvedRepo = { ...e.repo, ref: req.repo?.ref ?? e.repo.ref };
    const cred = await gitCredential(ctx, { url: repo.url, teamId: thread.teamId ?? null, userId: thread.createdBy ?? null, sessionId: thread.sessionId }, token);
    const noteId = `env-${thread.id}`;
    const title = `Environment ${e.name}`;
    note(ctx, thread.id, noteId, title, "running", fromSnapshot ? "from its snapshot" : "setting up on this machine");
    let res: RepoEnsureResult;
    try {
      // From a current snapshot nothing is fetched: the start stays fast. A stale one is updated.
      res = await ensureOnMachine(ctx, machine.id, repo, { cred, update: fromSnapshot && (replaced || !!this.staleness(e) || e.fetchOnStart) });
      if (!fromSnapshot) await this.setupOnce(e, hash, machine.id, res.cwd, env);
    } catch (err) {
      note(ctx, thread.id, noteId, title, "failed", (err as Error).message);
      throw err;
    }
    note(ctx, thread.id, noteId, title, "done", `${res.dir} at ${res.head.slice(0, 12)}${res.warning ? ` (${res.warning})` : ""}`);
    ctx.control.updateThread(thread.id, { repo: threadRepo(repo, res) });
    return { cwd: res.cwd, env: Object.keys(env).length ? env : undefined };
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
    return e ? this.sessionEnv(e) : undefined;
  }

  async remove(e: Env) {
    this.gitTokens.delete(e.id);
    this.tokenStore.del(e.id);
    this.envVars.delete(e.id);
    this.envStore.del(e.id);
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

sessionEnvHooks.push((thread, ctx) => of(ctx).envForThread(thread));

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
  routes,
  placeThread: async (req, principal, ctx) => (req.environmentId ? of(ctx).place(req as RepoThreadRequest, principal) : null),
  beforeSessionStart: async ({ thread, machine, req }, ctx) => (req.environmentId ? of(ctx).prepare(thread, machine, req as RepoThreadRequest) : undefined),
};
