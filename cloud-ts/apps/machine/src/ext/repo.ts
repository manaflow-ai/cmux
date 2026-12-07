import { existsSync, mkdirSync, readdirSync, renameSync, rmSync, statSync } from "node:fs";
import { dirname, join, relative, resolve, sep } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import {
  REPO_NS,
  type RepoDetachRequest,
  type RepoDetachResult,
  type RepoEnsureRequest,
  type RepoEnsureResult,
  type RepoListResult,
  type RepoRunLog,
  type RepoRunRequest,
  type RepoRunResult,
} from "@cloud-ts/protocol/ext/repo";
import type { MachineApi, MachineExt } from "./types.ts";

// Machine side of repos and environments: clone or reuse a checkout, run a setup script with
// its output streamed back, list checkouts, and close a session before it moves to another
// folder. The credential contract is in packages/protocol/src/ext/repo.ts.

/** Reads the token from the git process's environment, so it never lands on disk or in a URL. */
const CREDENTIAL_HELPER =
  "!f() { if test \"$1\" = get && test -n \"$GIT_TOKEN\"; then printf 'username=%s\\npassword=%s\\n' \"${GIT_USERNAME:-x-access-token}\" \"$GIT_TOKEN\"; fi; }; f";

const URL_OK = /^(?:https?:\/\/|ssh:\/\/|git:\/\/|file:\/\/|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:)\S+$/;
const REF_OK = /^[A-Za-z0-9][A-Za-z0-9._/-]*$/;

type Cred = { token?: string; username?: string };
type GitResult = { code: number | null; out: string; err: string };

function redact(s: string, cred: Cred) {
  let out = s.replace(/(\w+:\/\/)[^/@\s]+@/g, "$1***@");
  if (cred.token) out = out.split(cred.token).join("***");
  return out;
}

/** A clone or fetch that moves fewer than 1 kB/s for this long is given up by git itself (the remote went quiet). */
const GIT_STALL_SECONDS = 60;
/** The longest one git command may take: past it the command is stopped and fails in words (a clone that hangs never ends a start). */
export const GIT_TIMEOUT_MS = 10 * 60_000;

export async function git(home: string, cwd: string, args: string[], cred: Cred = {}, timeoutMs = GIT_TIMEOUT_MS): Promise<GitResult> {
  // An explicit token wins over any helper the machine has; without one ours is only added.
  const pre = cred.token ? ["-c", "credential.helper=", "-c", `credential.helper=${CREDENTIAL_HELPER}`] : ["-c", `credential.helper=${CREDENTIAL_HELPER}`];
  // Nothing here may wait for a person: no prompt on a terminal, none from an askpass program or ssh, and a remote that stops sending ends the command.
  const env: Record<string, string | undefined> = {
    ...process.env,
    HOME: home,
    GIT_TERMINAL_PROMPT: "0",
    GIT_ASKPASS: "",
    SSH_ASKPASS: "",
    GCM_INTERACTIVE: "never",
    GIT_SSH_COMMAND: process.env.GIT_SSH_COMMAND ?? "ssh -o BatchMode=yes -o ConnectTimeout=20",
    GIT_HTTP_LOW_SPEED_LIMIT: "1000",
    GIT_HTTP_LOW_SPEED_TIME: String(GIT_STALL_SECONDS),
  };
  if (cred.token) env.GIT_TOKEN = cred.token;
  if (cred.username) env.GIT_USERNAME = cred.username;
  // In a session of its own where the system has `setsid`: git's helpers (git-remote-https, ssh) are stopped with it.
  const setsid = process.platform === "linux" ? Bun.which("setsid") : null;
  const p = Bun.spawn([...(setsid ? [setsid] : []), "git", ...pre, ...args], { cwd, env: env as Record<string, string>, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  const read = (stream: ReadableStream<Uint8Array>) => {
    const got = { text: "" };
    const dec = new TextDecoder();
    const done = (async () => {
      const r = stream.getReader();
      for (;;) {
        const { done, value } = await r.read();
        if (done) break;
        got.text += dec.decode(value, { stream: true });
      }
    })().catch(() => {});
    return { got, done };
  };
  const out = read(p.stdout);
  const err = read(p.stderr);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<"late">((r) => (timer = setTimeout(() => r("late"), timeoutMs)));
  const ended = await Promise.race([Promise.all([p.exited, out.done, err.done]).then(() => "ended" as const), late]);
  clearTimeout(timer);
  if (ended === "late") {
    try {
      if (setsid) process.kill(-p.pid, "SIGKILL");
    } catch {}
    p.kill("SIGKILL");
    // What a helper that outlives git still holds open is not waited for.
    return { code: 124, out: out.got.text.trim(), err: `${redact(err.got.text.trim(), cred)}\n[timed out after ${Math.round(timeoutMs / 1000)} s]`.trim() };
  }
  return { code: p.exitCode, out: out.got.text.trim(), err: redact(err.got.text.trim(), cred) };
}

function must(r: GitResult, what: string): GitResult {
  if (r.code !== 0) throw new Error(`${what} failed: ${r.err.split("\n").slice(-4).join("\n") || `exit ${r.code}`}`);
  return r;
}

const isCheckout = (dir: string) => existsSync(join(dir, ".git"));

function normalizeRemote(url: string) {
  return url
    .replace(/(\w+:\/\/)[^/@]+@/, "$1")
    .replace(/\/+$/, "")
    .replace(/\.git$/i, "");
}

/** `repos/<owner>/<name>` from the last two parts of a remote URL. */
export function defaultRepoDir(url: string): string {
  const clean = url.replace(/[?#].*$/, "").replace(/\/+$/, "").replace(/\.git$/, "");
  const segs = clean
    .split(/[/:]+/)
    .filter(Boolean)
    .map((s) => s.replace(/[^A-Za-z0-9._-]/g, "_"))
    .filter((s) => s !== "." && s !== "..");
  const name = segs.at(-1) ?? "repo";
  const owner = segs.length > 2 ? segs.at(-2)! : "_";
  return join("repos", owner, name);
}

function shortHash(s: string) {
  let h = 2166136261;
  for (let i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 16777619);
  return (h >>> 0).toString(16).padStart(8, "0");
}

const locks = new Map<string, Promise<unknown>>();
/** One clone or update per folder at a time; a second caller waits and then reuses the result. */
function locked<T>(key: string, f: () => Promise<T>): Promise<T> {
  const run = (locks.get(key) ?? Promise.resolve()).then(f, f);
  const tail = run.catch(() => {});
  locks.set(key, tail);
  void tail.then(() => {
    if (locks.get(key) === tail) locks.delete(key);
  });
  return run;
}

async function checkout(home: string, dir: string, ref: string, cred: Cred, depth: number | null) {
  const g = (...a: string[]) => git(home, dir, a, cred);
  const d = depth ? ["--depth", String(depth)] : [];
  // A local branch, a fetched remote branch (git makes the tracking branch), a tag or a commit.
  const first = await g("checkout", ref, "--");
  if (first.code === 0) return;
  if ((await g("fetch", ...d, "origin", `+refs/heads/${ref}:refs/remotes/origin/${ref}`)).code === 0) {
    // A shallow clone tracks one branch only: add this one, so git sets up its upstream.
    if (depth) await g("remote", "set-branches", "--add", "origin", ref);
    must(await g("checkout", ref, "--"), `checkout ${ref}`);
    return;
  }
  // A tag or a commit the clone does not have yet.
  const f = await g("fetch", ...d, "origin", ref);
  if (f.code !== 0) throw new Error(`checkout ${ref} failed: ${first.err.split("\n").at(-1) || f.err.split("\n").at(-1)}`);
  must(await g("checkout", "--detach", "FETCH_HEAD"), `checkout ${ref}`);
}

export async function ensureRepo(req: RepoEnsureRequest, home: string): Promise<RepoEnsureResult> {
  const t0 = performance.now();
  if (typeof req.url !== "string" || !URL_OK.test(req.url)) throw new Error("repo url must be an http(s), ssh, git or file URL");
  if (req.ref !== undefined && !REF_OK.test(req.ref)) throw new Error(`bad ref ${JSON.stringify(req.ref)}`);
  const cred: Cred = { token: req.token || undefined, username: req.username || undefined };
  const mode = req.mode ?? "blobless";
  const depth = Math.max(1, Math.floor(req.depth ?? 1));

  let rel = req.dir ?? defaultRepoDir(req.url);
  let abs = resolve(home, rel);
  if (abs !== home && !abs.startsWith(home + sep)) throw new Error("dir must stay inside the home folder");
  if (abs === home) throw new Error("dir must be a folder inside the home folder");
  const origin = async (dir: string) => (await git(home, dir, ["config", "--get", "remote.origin.url"])).out;
  if (isCheckout(abs) && normalizeRemote(await origin(abs)) !== normalizeRemote(req.url)) {
    if (req.dir) throw new Error(`${rel} holds a different repository`);
    // Another repository with the same owner/name already lives there: use a sibling folder.
    rel = `${rel}-${shortHash(normalizeRemote(req.url))}`;
    abs = resolve(home, rel);
  }

  return locked(abs, async () => {
    const reused = isCheckout(abs);
    let warning: string | undefined;
    if (reused) {
      const g = (...a: string[]) => git(home, abs, a, cred);
      const shallow = (await g("rev-parse", "--is-shallow-repository")).out === "true";
      const known = req.ref ? (await g("rev-parse", "--verify", "--quiet", `${req.ref}^{commit}`)).code === 0 : true;
      const fetched = req.update || !known;
      if (fetched) {
        const f = await g("fetch", "--prune", ...(shallow ? ["--depth", String(depth)] : []), "origin");
        if (f.code !== 0) {
          if (req.strictUpdate) must(f, "fetch");
          warning = `fetch failed, kept the existing checkout: ${f.err.split("\n").at(-1) ?? ""}`;
        }
      }
      if (req.ref) await checkout(home, abs, req.ref, cred, shallow ? depth : null);
      // Move a branch forward to its remote; for strict updates of a fresh snapshot checkout,
      // also reset a clean diverged/force-pushed branch to its upstream instead of staying stale.
      if (fetched && !warning) {
        const merged = await g("merge", "--ff-only", "@{u}");
        if (merged.code !== 0 && req.strictUpdate) {
          const hasUpstream = (await g("rev-parse", "--verify", "--quiet", "@{u}")).code === 0;
          const dirty = (await g("status", "--porcelain")).out;
          if (hasUpstream && !dirty) must(await g("reset", "--hard", "@{u}"), "reset");
        }
      }
    } else {
      if (existsSync(abs) && (!statSync(abs).isDirectory() || readdirSync(abs).length)) throw new Error(`${rel} exists and is not a git checkout`);
      mkdirSync(dirname(abs), { recursive: true });
      // Clone beside the target and rename, so a half-made clone never looks like a checkout.
      const tmp = `${abs}.clone-${shortHash(`${Date.now()}-${Math.random()}`)}`;
      try {
        const how = mode === "shallow" ? ["--depth", String(depth)] : mode === "full" ? [] : ["--filter=blob:none"];
        must(await git(home, dirname(abs), ["clone", ...how, ...(req.ref ? ["--no-checkout"] : []), "--", req.url, tmp], cred), "clone");
        if (req.ref) await checkout(home, tmp, req.ref, cred, mode === "shallow" ? depth : null);
        must(await git(home, tmp, ["config", "credential.helper", CREDENTIAL_HELPER]), "config");
        rmSync(abs, { recursive: true, force: true });
        renameSync(tmp, abs);
      } catch (e) {
        rmSync(tmp, { recursive: true, force: true });
        throw e;
      }
    }
    const head = must(await git(home, abs, ["rev-parse", "HEAD"]), "rev-parse").out;
    const branch = (await git(home, abs, ["symbolic-ref", "--short", "-q", "HEAD"])).out || null;
    return { cwd: abs, dir: rel, head, branch, reused, ms: Math.round(performance.now() - t0), warning };
  });
}

const ISOLATED_ENV_KEYS = [
  "PATH",
  "LANG",
  "LC_ALL",
  "TMPDIR",
  "USER",
  "SHELL",
  "TERM",
  "XDG_CACHE_HOME",
  "XDG_CONFIG_HOME",
  "XDG_DATA_HOME",
  "CARGO_HOME",
  "RUSTUP_HOME",
  "GOPATH",
  "GOMODCACHE",
  "GOCACHE",
  "BUN_INSTALL",
  "UV_CACHE_DIR",
  "NPM_CONFIG_CACHE",
  "PNPM_HOME",
  "COREPACK_HOME",
  "SSL_CERT_FILE",
  "SSL_CERT_DIR",
  "NODE_EXTRA_CA_CERTS",
  "HTTP_PROXY",
  "HTTPS_PROXY",
  "NO_PROXY",
  "http_proxy",
  "https_proxy",
  "no_proxy",
] as const;

function buildRunEnv(api: MachineApi, req: RepoRunRequest): Record<string, string> {
  if (!req.isolated) return { ...process.env, HOME: api.home, CI: "1", ...req.env } as Record<string, string>;
  const out: Record<string, string> = {};
  for (const k of ISOLATED_ENV_KEYS) {
    const v = process.env[k];
    if (v !== undefined) out[k] = v;
  }
  out.HOME = api.home;
  out.CI = "1";
  if (req.env) Object.assign(out, req.env);
  return out;
}

async function run(req: RepoRunRequest, api: MachineApi): Promise<RepoRunResult> {
  const t0 = performance.now();
  const bash = Bun.which("bash");
  // Stop at the first failing command; stderr joins stdout so the log keeps its order.
  const cmd = bash ? [bash, "-e", "-o", "pipefail", "-c", `exec 2>&1\n${req.script}`] : ["/bin/sh", "-e", "-c", `exec 2>&1\n${req.script}`];
  const cwd = req.cwd ?? api.home;
  mkdirSync(cwd, { recursive: true });
  const proc = Bun.spawn(cmd, {
    cwd,
    env: buildRunEnv(api, req),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "ignore",
  });
  let timedOut = false;
  const timer = req.timeoutMs
    ? setTimeout(() => {
        timedOut = true;
        proc.kill("SIGKILL");
      }, req.timeoutMs)
    : null;
  const log = (data: string) => api.send({ op: "ext", ns: REPO_NS, type: "run.log", body: { jobId: req.jobId, data } satisfies RepoRunLog });
  const dec = new TextDecoder();
  const reader = proc.stdout.getReader();
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    const s = dec.decode(value, { stream: true });
    if (s) log(s);
  }
  const code = await proc.exited;
  if (timer) clearTimeout(timer);
  if (timedOut) log(`\n[timed out after ${req.timeoutMs} ms]\n`);
  return { code: timedOut ? null : code, timedOut, ms: Math.round(performance.now() - t0) };
}

async function list(api: MachineApi): Promise<RepoListResult> {
  const root = join(api.home, "repos");
  const dirs: string[] = [];
  const sub = (d: string) => {
    try {
      return readdirSync(d, { withFileTypes: true })
        .filter((e) => e.isDirectory())
        .map((e) => join(d, e.name));
    } catch {
      return [];
    }
  };
  for (const owner of sub(root)) for (const d of sub(owner)) if (isCheckout(d)) dirs.push(d);
  const repos = await Promise.all(
    dirs.map(async (cwd) => {
      const q = async (...a: string[]) => (await git(api.home, cwd, a)).out || null;
      const url = await q("config", "--get", "remote.origin.url");
      return {
        dir: relative(api.home, cwd),
        cwd,
        url: url && redact(url, {}),
        head: await q("rev-parse", "HEAD"),
        branch: await q("symbolic-ref", "--short", "-q", "HEAD"),
      };
    }),
  );
  const sessions = [...api.sessions].map(([sessionId, s]) => ({ sessionId, cwd: s.cwd }));
  return { repos, sessions };
}

export const repo: MachineExt = {
  ns: REPO_NS,
  async handle(msg: Ext, api: MachineApi) {
    switch (msg.type) {
      case "ensure":
        return api.reply(msg, await ensureRepo(msg.body as RepoEnsureRequest, api.home));
      case "run":
        return api.reply(msg, await run(msg.body as RepoRunRequest, api));
      case "list":
        return api.reply(msg, await list(api));
      case "detach": {
        const s = api.sessions.get((msg.body as RepoDetachRequest).sessionId);
        s?.close();
        return api.reply(msg, { closed: !!s } satisfies RepoDetachResult);
      }
      default:
        if (msg.id) api.reply(msg, { error: `unknown repo request ${msg.type}` });
    }
  },
};
