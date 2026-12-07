import type { ChatEvent, MachineInfo, RepoRef, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import {
  REPO_NS,
  type RepoCdRequest,
  type RepoCdResponse,
  type RepoCloneMode,
  type RepoDetachResult,
  type RepoEnsureRequest,
  type RepoEnsureResult,
  type RepoListResult,
  type RepoRunLog,
  type RepoRunRequest,
  type RepoRunResult,
  type RepoSpec,
  type RepoThreadRequest,
} from "@cloud-ts/protocol/ext/repo";
import { visibleTo } from "../control.ts";
import { isLocalNetGitUrl, portableGitRemote } from "@cloud-ts/protocol/ext/github";
import { Refused } from "../refusal.ts";
import type { Feature, FeatureCtx } from "./types.ts";

// Repos: start a chat in a repository (clone on the machine before the session starts, or reuse
// the checkout that is there), pick a branch/tag/commit, and move an existing thread into a repo.
// The machine side is apps/machine/src/ext/repo.ts. The `environments` feature builds on the
// helpers exported here.

const json = (v: unknown, status = 200) => Response.json(v, { status });

/** Where `owner` + `name` point when a request gives no URL. Override: CLOUD_TS_REPO_URL_TEMPLATE. */
const DEFAULT_URL_TEMPLATE = "https://github.com/{owner}/{name}.git";
const CLONE_TIMEOUT_MS = 15 * 60_000;
const NAME_OK = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

export type ResolvedRepo = { url: string; owner: string; name: string; ref?: string };

const hostOf = (url: string | undefined): string | null => {
  try {
    return url ? new URL(url.replace("{owner}", "o").replace("{name}", "n")).host.toLowerCase() : null;
  } catch {
    return null;
  }
};
const ownHosts = (env: Record<string, string | undefined>) => [hostOf(env.CLOUD_TS_REPO_URL_TEMPLATE), hostOf(env.CLOUD_TS_GITHUB_WEB_URL)].filter((h): h is string => !!h);
const sameHost = (url: string, host: string) => hostOf(url) === host;

/** Turn a request's repo into a clone URL plus the owner/name shown to people. Throws on a bad spec. */
export function resolveRepo(spec: RepoSpec | null | undefined, env: Record<string, string | undefined>): ResolvedRepo {
  if (!spec || typeof spec !== "object") throw new Error("repo must be { url } or { owner, name }");
  const ref = spec.ref || undefined;
  if (ref !== undefined && typeof ref !== "string") throw new Error("repo.ref must be a string");
  if (spec.url) {
    if (typeof spec.url !== "string") throw new Error("repo.url must be a string");
    // A proxy of the person's computer in front of GitHub is GitHub. Where the machines are not on that computer
    // (CLOUD_TS_REPO_REFUSE_LOCAL=1, a hosted deployment), any other address only it reaches (loopback, a private
    // network) is refused here, before a machine is asked to clone it. The deployment's own host (its template's,
    // a GitHub Enterprise in its network) is the exception.
    const url = portableGitRemote(spec.url);
    if (env.CLOUD_TS_REPO_REFUSE_LOCAL === "1" && isLocalNetGitUrl(url) && !ownHosts(env).some((h) => sameHost(url, h)))
      throw new Error("repo.url is an address only your computer reaches (loopback or a private network); name the repository's own URL");
    spec = { ...spec, url };
    const segs = spec.url!
      .replace(/[?#].*$/, "")
      .replace(/\/+$/, "")
      .replace(/\.git$/, "")
      .split(/[/:]+/)
      .filter(Boolean);
    return { url: spec.url!, owner: spec.owner ?? (segs.length > 2 ? segs.at(-2)! : ""), name: spec.name ?? segs.at(-1) ?? "repo", ref };
  }
  if (!spec.owner || !spec.name || !NAME_OK.test(spec.owner) || !NAME_OK.test(spec.name)) throw new Error("repo must be { url } or { owner, name }");
  const template = env.CLOUD_TS_REPO_URL_TEMPLATE ?? DEFAULT_URL_TEMPLATE;
  return { url: template.replace("{owner}", spec.owner).replace("{name}", spec.name), owner: spec.owner, name: spec.name, ref };
}

/**
 * Where a repository is checked out under the machine's home, when the deployment says (`CLOUD_TS_REPO_DIR`, with
 * `{owner}` and `{name}`): a host whose machines may already hold the checkout (an image or a snapshot made with
 * it at `work/{name}`) names that folder, so a thread uses the one that is there instead of cloning a second.
 * Unset, or a repository without the part the template names: the agent's default (`repos/<owner>/<name>`).
 */
export function repoDir(repo: ResolvedRepo, env: Record<string, string | undefined>): string | undefined {
  const template = env.CLOUD_TS_REPO_DIR;
  if (!template) return undefined;
  if ((template.includes("{owner}") && !NAME_OK.test(repo.owner)) || !NAME_OK.test(repo.name)) return undefined;
  const dir = template.replace("{owner}", repo.owner).replace("{name}", repo.name);
  return /^[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)*$/.test(dir) && !dir.split("/").some((p) => p === "." || p === "..") ? dir : undefined;
}

// ---- credentials (the contract is in packages/protocol/src/ext/repo.ts) ----

export type GitCredential = { token: string; username?: string };
/** `sessionId`: the thread's session, when a thread asks (a carried login is per session). */
/** `req`: the start request, when a thread's start asks: a provider may take what the request carries for the session (a login) before it answers. */
export type GitCredentialAsk = { url: string; teamId: string | null; userId: string | null; sessionId?: string; req?: unknown; machineId?: string };
export type GitCredentialProvider = (
  a: GitCredentialAsk,
  ctx: FeatureCtx,
) => GitCredential | null | Promise<GitCredential | null>;

/** Another feature (e.g. a GitHub connection) pushes a provider here in its `init`. First non-null wins. */
export const gitCredentialProviders: GitCredentialProvider[] = [];

/** The credential for a clone: the explicit token when given, else the first provider's answer. */
export async function gitCredential(
  ctx: FeatureCtx,
  a: GitCredentialAsk,
  explicit?: string | null,
): Promise<GitCredential | null> {
  if (explicit) return { token: explicit };
  for (const p of gitCredentialProviders) {
    const c = await p(a, ctx);
    if (c) return c;
  }
  return null;
}

// ---- machine calls ----

export function ensureOnMachine(
  ctx: FeatureCtx,
  machineId: string,
  repo: ResolvedRepo,
  o: { cred?: GitCredential | null; update?: boolean; strictUpdate?: boolean; mode?: RepoCloneMode } = {},
): Promise<RepoEnsureResult> {
  const body: RepoEnsureRequest = {
    url: repo.url,
    ref: repo.ref,
    token: o.cred?.token,
    username: o.cred?.username,
    update: o.update,
    strictUpdate: o.strictUpdate,
    mode: o.mode,
  };
  const dir = repoDir(repo, ctx.env);
  if (dir) body.dir = dir;
  return ctx.requestMachine<RepoEnsureResult>(machineId, REPO_NS, "ensure", body, CLONE_TIMEOUT_MS);
}

const logSinks = new Map<string, (data: string) => void>();

/** Run a shell script on a machine; `onLog` gets its output as it is written. */
export async function runOnMachine(
  ctx: FeatureCtx,
  machineId: string,
  o: { script: string; cwd?: string; env?: Record<string, string>; timeoutMs: number; isolated?: boolean },
  onLog: (data: string) => void,
): Promise<RepoRunResult> {
  const jobId = newId("job");
  logSinks.set(jobId, onLog);
  try {
    const body: RepoRunRequest = { jobId, script: o.script, cwd: o.cwd, env: o.env, timeoutMs: o.timeoutMs, isolated: o.isolated };
    return await ctx.requestMachine<RepoRunResult>(machineId, REPO_NS, "run", body, o.timeoutMs + 30_000);
  } finally {
    logSinks.delete(jobId);
  }
}

/** A progress line in the thread's log (one tool card per `id`; later calls update it). */
export function note(ctx: FeatureCtx, threadId: string, id: string, title: string, status: Extract<ChatEvent, { t: "tool" }>["status"], detail?: string) {
  ctx.control.append(threadId, { t: "tool", id, title, status, detail });
}

/** The thread's `repo` field: owner/name/ref as the core type has them, plus the clone URL. */
export function threadRepo(repo: ResolvedRepo, res: RepoEnsureResult): RepoRef {
  const r: RepoRef & { url: string } = { owner: repo.owner, name: repo.name, ref: repo.ref ?? res.branch ?? undefined, url: repo.url };
  return r;
}

/**
 * git's words as the person may read them. A machine reaches GitHub through its own cache on a loopback port
 * (`http://127.0.0.1:47380/github.com/acme/app.git`): that address is no place of the person's, so it is said as
 * the repository's own. A login in a URL and a token in the text are left out.
 */
export function publicGitText(text: string): string {
  return text
    .replace(/\bhttps?:\/\/(?:[^\s/@'"]+@)?(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?\/(?:github\.com\/)?/g, "https://github.com/")
    .replace(/\b(https?:\/\/)[^\s/@'"]+@/g, "$1")
    .replace(/\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b/g, "(token)");
}

/**
 * Why a clone failed, as the start card says it: where the repository is (github.com/owner/name), and which of the
 * things a person can act on it was. GitHub answers "not found" for a repository that does not exist and for a
 * private one the login cannot read alike, so both are said, with whether a GitHub login went with the clone.
 * git's own last lines follow, for whatever this does not name.
 */
export function cloneFailureText(repo: { url: string; owner: string; name: string }, raw: string, o: { credential: boolean; timeoutMs?: number }): string {
  const text = publicGitText(raw);
  // A deployment that clones through a cache of its own names a loopback address: the repository is GitHub's.
  const named = /^(?:\w+:\/\/)?(?:[^@/\s]+@)?(\[[^\]]+\]|[A-Za-z0-9.-]+)/.exec(repo.url.replace(/^(\w+:\/\/)[^/@]+@/, "$1"))?.[1];
  const host = !named || /^(127\.0\.0\.1|localhost|\[::1\])$/.test(named) ? "github.com" : named;
  const where = `${host}/${repo.owner ? `${repo.owner}/` : ""}${repo.name}`;
  const login = o.credential
    ? "the GitHub account connected to cmux Cloud cannot read it. Check the name, or give that account access to the repository"
    : "it is private and no GitHub account went with this chat. Check the name, or connect GitHub in Settings > Cloud";
  if (/the machine did not connect$/.test(raw.trim())) return `${where} was not cloned: the Cloud machine stopped answering before the clone began. Send again to retry.`;
  if (/timed out$/.test(raw.trim()) || /\[timed out/.test(raw))
    return `${where} did not finish cloning within ${Math.round((o.timeoutMs ?? CLONE_TIMEOUT_MS) / 60_000)} minutes: the machine could not reach ${host}, or the repository is very large. Send again to retry.`;
  if (/repository .* not found|Repository not found|returned error: 404/i.test(text)) return `${where} was not found: it does not exist, or ${login}.\n${text}`;
  if (/Authentication failed|could not read Username|could not read Password|terminal prompts disabled|returned error: 40[13]|Permission denied/i.test(text))
    return `${where} refused the clone: ${o.credential ? "the GitHub account connected to cmux Cloud has no access to it, or its login ran out. Connect GitHub again in Settings > Cloud, or give that account access" : "it needs a GitHub login and none went with this chat. Connect GitHub in Settings > Cloud"}.\n${text}`;
  if (/Could not resolve host|Failed to connect|Connection timed out|Connection refused|returned error: 5\d\d|early EOF|RPC failed|low speed/i.test(text))
    return `${where} could not be reached from the machine (the network, or ${host} itself). Send again to retry.\n${text}`;
  return text.includes(where) || text.includes(`${repo.owner}/${repo.name}`) ? text : `${where}: ${text}`;
}

/** Extra session env for a thread that moves to another folder (environments add theirs here). */
export const sessionEnvHooks: ((thread: ThreadInfo, ctx: FeatureCtx) => Record<string, string> | undefined)[] = [];

export type RepoReadyEvent = {
  thread: ThreadInfo;
  machine: MachineInfo;
  req: RepoThreadRequest;
  repo: ResolvedRepo;
  res: RepoEnsureResult;
  usedCredential: boolean;
};

/** Features notified after a plain repo clone succeeds (e.g. automatic background snapshots). */
export const repoReadyHooks: ((ev: RepoReadyEvent, ctx: FeatureCtx) => void)[] = [];

const preparedThreads = new WeakMap<FeatureCtx, Set<string>>();

/** Mark a thread whose repository was already prepared by an earlier feature (e.g. an automatic snapshot boot). */
export function markThreadRepoPrepared(ctx: FeatureCtx, threadId: string) {
  let s = preparedThreads.get(ctx);
  if (!s) preparedThreads.set(ctx, (s = new Set()));
  s.add(threadId);
}

export const repos: Feature = {
  name: "repos",

  onMachineExt(_machineId, msg) {
    if (msg.ns !== REPO_NS || msg.type !== "run.log") return;
    const b = msg.body as RepoRunLog | undefined;
    if (b && typeof b.data === "string") logSinks.get(b.jobId)?.(b.data);
  },

  async beforeSessionStart({ thread, machine, req }, ctx) {
    const r = req as RepoThreadRequest;
    if (preparedThreads.get(ctx)?.delete(thread.id)) return; // already prepared (e.g. booted from an auto snapshot)
    if (!r.repo || r.environmentId) return; // an environment thread is the environments feature's
    const repo = resolveRepo(r.repo, ctx.env);
    const cred = await gitCredential(ctx, { url: repo.url, teamId: thread.teamId ?? null, userId: thread.createdBy ?? null, sessionId: thread.sessionId, req, machineId: machine.id }, r.gitToken);
    const label = `${repo.owner ? `${repo.owner}/` : ""}${repo.name}${repo.ref ? ` @ ${repo.ref}` : ""}`;
    const noteId = `repo-${thread.id}`;
    note(ctx, thread.id, noteId, `Clone ${label}`, "running");
    let res: RepoEnsureResult;
    try {
      res = await ensureOnMachine(ctx, machine.id, repo, { cred });
    } catch (e) {
      // A refusal has its own words (the machine was deleted, a plan's limit); anything else is the clone's.
      const why = e instanceof Refused ? publicGitText(e.message) : cloneFailureText(repo, (e as Error).message, { credential: !!cred });
      note(ctx, thread.id, noteId, `Clone ${label}`, "failed", why);
      // The start ends here, in the code the start card has a state for (its words, Retry): where the repository is and why it did not come.
      if (e instanceof Refused) throw e;
      throw new Refused("cloud_start_failed", why, { retryable: true, reason: "repo_clone_failed", repo: label }, 502);
    }
    note(ctx, thread.id, noteId, `${res.reused ? "Use" : "Clone"} ${label}`, "done", `${res.dir} at ${res.head.slice(0, 12)}`);
    ctx.control.updateThread(thread.id, { repo: threadRepo(repo, res) });
    for (const h of repoReadyHooks) h({ thread, machine, req: r, repo, res, usedCredential: !!cred }, ctx);
    return { cwd: res.cwd, env: r.gitToken ? { GIT_TOKEN: r.gitToken } : undefined };
  },

  routes(ctx) {
    const { control } = ctx;
    return {
      // "cd to a repo" for an existing thread: checkout on its machine, then its session starts
      // again in that folder.
      "POST /v1/threads/:id/repo": async (req, rc) => {
        const t = control.getThread(req.params.id!);
        if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
        if (!t.machineId || !control.getMachine(t.machineId)) return json({ error: "thread has no machine yet" }, 409);
        if (t.marks.session_sent === undefined) return json({ error: "thread is still starting" }, 409);
        if (t.status === "working") return json({ error: "thread is working; cancel the turn or wait for it" }, 409);
        const b = (await req.json().catch(() => ({}))) as RepoCdRequest;
        let repo: ResolvedRepo;
        try {
          repo = resolveRepo(b.repo, ctx.env);
        } catch (e) {
          return json({ error: (e as Error).message }, 400);
        }
        const machineId = t.machineId;
        try {
          if (control.getMachine(machineId)?.state === "paused") await control.resumeMachine(machineId);
          const cred = await gitCredential(ctx, { url: repo.url, teamId: t.teamId ?? null, userId: t.createdBy ?? null, sessionId: t.sessionId }, b.gitToken);
          const checkout = await ensureOnMachine(ctx, machineId, repo, { cred, update: b.update, mode: b.mode });
          await ctx.requestMachine<RepoDetachResult>(machineId, REPO_NS, "detach", { sessionId: t.sessionId });
          let env: Record<string, string> = {};
          for (const h of sessionEnvHooks) env = { ...env, ...h(t, ctx) };
          if (b.gitToken) env.GIT_TOKEN = b.gitToken;
          const thread = control.updateThread(t.id, { cwd: checkout.cwd, repo: threadRepo(repo, checkout) });
          note(ctx, t.id, `cd-${newId("n")}`, `cd ${repo.owner ? `${repo.owner}/` : ""}${repo.name}`, "done", `${checkout.dir} at ${checkout.head.slice(0, 12)}`);
          if (b.prompt) control.append(t.id, { t: "user", text: b.prompt });
          ctx.sendToMachine(machineId, {
            op: "session.start",
            sessionId: t.sessionId,
            agent: t.agent,
            model: t.model ?? undefined,
            effort: t.effort ?? undefined,
            mode: t.mode ?? undefined,
            cwd: checkout.cwd,
            env: Object.keys(env).length ? env : undefined,
            prompt: b.prompt,
          });
          return json({ thread, checkout } satisfies RepoCdResponse);
        } catch (e) {
          return json({ error: (e as Error).message }, 400);
        }
      },

      "GET /v1/machines/:id/repos": async (req, rc) => {
        const m = control.getMachine(req.params.id!);
        if (!m || !visibleTo(rc.principal, m.teamId)) return json({ error: "not found" }, 404);
        if (!control.isLinked(m.id)) return json({ error: "machine is not connected" }, 409);
        return json(await ctx.requestMachine<RepoListResult>(m.id, REPO_NS, "list", undefined, 30_000));
      },
    };
  },
};
