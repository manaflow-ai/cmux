import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { realpath } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { newId } from "@cloud-ts/protocol";
import {
  GITHUB_ENV,
  GITHUB_NS,
  GITHUB_TOKEN_USER,
  type GitIdentity,
  type GithubAccessDetail,
  type GithubAccount,
  type GithubAccountInfo,
  type GithubAccountsSync,
  type GithubErrorCode,
  type GithubForget,
  type GithubMachineStatus,
  type GithubTokenError,
  type GithubTokenRequest,
  type GithubTokenResult,
  cleanGitIdentity,
  parseRepoPath,
} from "@cloud-ts/protocol/ext/github";
import type { MachineApi, MachineExt } from "./types.ts";

// git and gh on the machine, with no GitHub secret on disk but the person's own gh accounts.
//
// git asks a credential helper, and gh runs through a wrapper; both are small shell scripts
// that ask this process over a unix socket. This process answers from memory, or asks the
// control plane over the machine link (Ext "token"), which mints a token for that one repo
// or hands back the login the person carried for the session. A cached token is dropped
// while it still has ten minutes left, so every git or gh run starts with a live one.
//
// The wiring is this process's own environment (PATH, GIT_CONFIG_*, GH_CONFIG_DIR), set when
// the module loads, before any harness, terminal or exec is spawned. See the env contract in
// packages/protocol/src/ext/github.ts.
//
// The person's gh accounts (every host and user of their computer's gh, "accounts" from the
// control plane) are written to the machine user's own gh folder, so the real gh has them
// (`gh auth status` lists them, `gh pr create` uses the active one) and the gh wrapper hands
// over to it. They are deleted when the login is forgotten and before a snapshot ("seal").
// A gh folder this process did not write (the person ran `gh auth login` here) is left alone.

const REFRESH_BEFORE_MS = 10 * 60_000; // ask again when an App token has less life than this
const LOGIN_CACHE_MS = 5 * 60_000; // a carried login has no expiry: re-check with the control plane this often
const ASK_TIMEOUT_MS = 30_000;
const HELPER = "git-credential-cloud-ts";

export type GithubPaths = { dir: string; binDir: string; helper: string; gh: string; sock: string; ghConfigDir: string; gitConfig: string };

export function githubPaths(home: string): GithubPaths {
  const dir = join(home, ".cloud-ts", "github");
  const binDir = join(dir, "bin");
  let sock = join(dir, "agent.sock");
  // A unix socket path is limited to about 100 bytes.
  if (Buffer.byteLength(sock) > 96) sock = join(tmpdir(), `cloud-ts-gh-${Bun.hash(home).toString(36)}.sock`);
  return { dir, binDir, helper: join(binDir, HELPER), gh: join(binDir, "gh"), sock, ghConfigDir: join(home, ".config", "gh"), gitConfig: join(dir, "gitconfig") };
}

/** The marker beside hosts.yml that says this process wrote it (so it may replace and delete it). */
const SYNCED_MARK = ".cloud-ts-synced";

/** gh's multi-account hosts.yml (gh 2.40 and later): every user per host, the active one on top. */
export function hostsYaml(accounts: GithubAccount[]): string {
  const q = (v: string) => JSON.stringify(v); // a YAML double-quoted scalar
  const byHost = new Map<string, GithubAccount[]>();
  for (const a of accounts) byHost.set(a.host, [...(byHost.get(a.host) ?? []), a]);
  let out = "# Written by cloud-ts from the person's own gh accounts; deleted when the login is forgotten.\n";
  for (const [host, list] of byHost) {
    const active = list.find((a) => a.active) ?? list[0]!;
    out += `${host}:\n    users:\n`;
    for (const a of list) out += `        ${a.user}:\n            oauth_token: ${q(a.token)}\n`;
    out += `    git_protocol: https\n    user: ${active.user}\n    oauth_token: ${q(active.token)}\n`;
  }
  return out;
}

const shQuote = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;

function helperScript(sock: string) {
  return `#!/bin/sh
# cloud-ts: git credential helper ("get", "store", "erase") and token client ("token [owner/name]").
# It asks the machine agent, which asks the control plane for a short-lived token. No secret is stored.
# With --hosts first: a host other than github.com, answered from the person's synced gh accounts.
sock="\${${GITHUB_ENV.sock}:-${sock}}"
hosts=
if [ "$1" = --hosts ]; then hosts=1; shift; fi
ask() {
  curl -sS --max-time 40 --unix-socket "$sock" \\
    --data-urlencode "op=$1" --data-urlencode "input=$2" \\
    --data-urlencode "cwd=$PWD" --data-urlencode "session=\${${GITHUB_ENV.session}:-}" \\
    http://cloud-ts/github 2>/dev/null
}
case "$1" in
  get|erase) out=$(ask "\${hosts:+hosts-}$1" "$(cat)") || exit 0 ;;
  token) out=$(ask token "$2") || { echo "cloud-ts: the machine agent did not answer" >&2; exit 1; } ;;
  *) exit 0 ;;
esac
case "$out" in
  error=*)
    echo "\${out#error=}" >&2
    [ "$1" = token ] && exit 1
    exit 0 ;;
esac
[ -n "$out" ] && printf '%s\\n' "$out"
exit 0
`;
}

function ghScript() {
  return `#!/bin/sh
# cloud-ts: runs the real gh with a fresh token for the repo, for this one process.
self_dir=$(cd "$(dirname "$0")" && pwd)
real=
rest=
old_ifs=$IFS
IFS=:
for d in $PATH; do
  [ "$d" = "$self_dir" ] && continue
  rest="\${rest:+$rest:}$d"
  if [ -z "$real" ] && [ -x "$d/gh" ]; then real="$d/gh"; fi
done
IFS=$old_ifs
# What runs next never finds this wrapper again (a gh that is itself a wrapper runs "gh" from PATH).
PATH=$rest
export PATH
if [ -z "$real" ]; then
  echo "cloud-ts: gh is not installed on this machine" >&2
  exit 127
fi
# A token or gh login the person set up on this machine wins.
if [ -n "\${GH_TOKEN:-}\${GITHUB_TOKEN:-}" ]; then exec "$real" "$@"; fi
hosts="\${GH_CONFIG_DIR:-\${XDG_CONFIG_HOME:-$HOME/.config}/gh}/hosts.yml"
if [ -f "$hosts" ] && grep -q "github.com" "$hosts" 2>/dev/null; then exec "$real" "$@"; fi
case "\${1:-}" in ""|version|--version|help|--help|-h|completion) exec "$real" "$@" ;; esac
repo="\${GH_REPO:-}"
prev=
for a in "$@"; do
  case "$prev" in -R|--repo) repo="$a" ;; esac
  case "$a" in --repo=*) repo="\${a#--repo=}" ;; esac
  prev="$a"
done
if [ -z "$repo" ]; then
  # The remote as written: "git remote get-url" answers with a proxy's address when the machine rewrites GitHub's.
  url=$(git config --get remote.origin.url 2>/dev/null)
  case "$url" in
    https://github.com/*) repo=\${url#https://github.com/} ;;
    git@github.com:*) repo=\${url#git@github.com:} ;;
    ssh://git@github.com/*) repo=\${url#ssh://git@github.com/} ;;
  esac
fi
repo=\${repo#https://github.com/}
repo=\${repo#github.com/}
token=$("$self_dir/${HELPER}" token "$repo")
if [ -n "$token" ]; then
  GH_TOKEN="$token" exec "$real" "$@"
fi
exec "$real" "$@"
`;
}

/**
 * The GitHub git talks to: github.com, or the control plane's own (CLOUD_TS_GITHUB_WEB_URL,
 * which it passes to its machines when it is not github.com: GitHub Enterprise, or a test's).
 */
export function githubOrigin(env: Record<string, string | undefined> = process.env): { origin: string; protocol: string; host: string } {
  let u: URL;
  try {
    u = new URL(env.CLOUD_TS_GITHUB_WEB_URL || "https://github.com");
  } catch {
    u = new URL("https://github.com");
  }
  return { origin: u.origin, protocol: u.protocol.replace(/:$/, ""), host: u.host.toLowerCase() };
}

/**
 * Writes the two scripts under `home` and points `env` (this process's environment) at
 * them. Safe to call again. Returns the paths.
 */
export function installGithubWiring(home: string, env: Record<string, string | undefined> = process.env): GithubPaths {
  const p = githubPaths(home);
  mkdirSync(p.binDir, { recursive: true });
  writeFileSync(p.helper, helperScript(p.sock));
  writeFileSync(p.gh, ghScript());
  chmodSync(p.helper, 0o755);
  chmodSync(p.gh, 0o755);
  const path = (env.PATH ?? "").split(":").filter((d) => d && d !== p.binDir);
  env.PATH = [p.binDir, ...path].join(":");
  env[GITHUB_ENV.sock] = p.sock;
  // The machine user's own gh folder, also on a local machine (whose HOME is this computer's).
  env.GH_CONFIG_DIR = p.ghConfigDir;
  // git reads GIT_CONFIG_KEY_<n>/VALUE_<n> after every config file, so this helper runs after
  // any the machine already has: a credential the person set up themselves wins.
  const helper = helperCommand(p);
  let n = Number(env.GIT_CONFIG_COUNT ?? 0) || 0;
  const already = Array.from({ length: n }, (_, i) => env[`GIT_CONFIG_VALUE_${i}`]).includes(helper);
  if (!already) {
    if (!existsSync(p.gitConfig)) writeFileSync(p.gitConfig, "");
    for (const [k, v] of [
      [`credential.${githubOrigin(env).origin}.helper`, helper],
      [`credential.${githubOrigin(env).origin}.useHttpPath`, "true"],
      ["credential.helper", `${helper} --hosts`],
      // Last, and a file: what `wireGitProxies` writes there later reaches a process that is already running.
      ["include.path", p.gitConfig],
    ] as const) {
      env[`GIT_CONFIG_KEY_${n}`] = k;
      env[`GIT_CONFIG_VALUE_${n}`] = v;
      n++;
    }
    env.GIT_CONFIG_COUNT = String(n);
  }
  wireGitProxies(home, env);
  return p;
}

const helperCommand = (p: GithubPaths) => (/^[\w./-]+$/.test(p.helper) ? p.helper : shQuote(p.helper));

/**
 * A git proxy of the machine itself: its image rewrites GitHub's URL to a loopback one for fetches (a git cache),
 * `url.http://127.0.0.1:<port>/<prefix>.insteadOf = https://github.com/`. git then asks for a credential for the
 * proxy's URL, not GitHub's, so the helper above is never asked and a private repo fails as "Repository not found".
 */
export type GitProxy = { origin: string; protocol: string; host: string; prefix: string; helpers: string[] };

let proxies: GitProxy[] = [];

const LOOPBACK = /^(127(\.\d{1,3}){3}|localhost|\[::1\])$/;

/** The machine's own git config, without what this process adds through the environment. */
function plainGit(home: string, env: Record<string, string | undefined>, args: string[]): string[] {
  const clean: Record<string, string | undefined> = { ...env, HOME: home, GIT_TERMINAL_PROMPT: "0" };
  for (const k of Object.keys(clean)) if (/^GIT_CONFIG_(COUNT|KEY_\d+|VALUE_\d+|PARAMETERS)$/.test(k)) delete clean[k];
  try {
    const r = Bun.spawnSync(["git", "config", ...args], { env: clean as Record<string, string>, cwd: existsSync(home) ? home : "/", stdout: "pipe", stderr: "ignore" });
    if (r.exitCode !== 0) return [];
    const lines = r.stdout.toString().split("\n");
    if (lines.at(-1) === "") lines.pop();
    return lines;
  } catch {
    return [];
  }
}

/** The loopback proxies the machine's git config puts in front of GitHub, each with the helpers the machine gives it. */
export function findGitProxies(home: string, env: Record<string, string | undefined> = process.env): GitProxy[] {
  const want = `${githubOrigin(env).origin}/`;
  const out: GitProxy[] = [];
  for (const line of plainGit(home, env, ["--get-regexp", "^url\\..*\\.insteadof$"])) {
    const m = /^url\.(\S+)\.insteadof (.*)$/i.exec(line);
    if (!m || m[2] !== want) continue;
    let u: URL;
    try {
      u = new URL(m[1]!);
    } catch {
      continue;
    }
    if (!/^https?:$/.test(u.protocol) || !LOOPBACK.test(u.hostname) || u.username || u.password) continue;
    const prefix = u.pathname.replace(/^\/+/, "");
    if ((prefix && !prefix.endsWith("/")) || !/^[\w./-]*$/.test(prefix) || out.some((p) => p.origin === u.origin)) continue;
    const all = plainGit(home, env, ["--get-all", `credential.${u.origin}.helper`]);
    out.push({ origin: u.origin, protocol: u.protocol.replace(/:$/, ""), host: u.host.toLowerCase(), prefix, helpers: all.slice(all.lastIndexOf("") + 1).filter(Boolean) });
  }
  return out;
}

const gitValue = (v: string) => `"${v.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;

/**
 * Points git's credential question for each such proxy at the helper first, then at the machine's own helpers (so a
 * public repo still passes with no login). Written to the file the environment includes, so it can be run again
 * when the proxy appears after this process started. Returns the proxies.
 */
export function wireGitProxies(home: string, env: Record<string, string | undefined> = process.env): GitProxy[] {
  const p = githubPaths(home);
  const found = findGitProxies(home, env);
  let text = "";
  for (const x of found) {
    text += `[credential ${gitValue(x.origin)}]\n\thelper =\n\thelper = ${gitValue(helperCommand(p))}\n`;
    for (const h of x.helpers) text += `\thelper = ${gitValue(h)}\n`;
    text += "\tuseHttpPath = true\n";
  }
  try {
    let have = "";
    try {
      have = readFileSync(p.gitConfig, "utf8");
    } catch {}
    if (have !== text) {
      mkdirSync(p.dir, { recursive: true });
      const tmp = `${p.gitConfig}.${process.pid}.tmp`;
      writeFileSync(tmp, text);
      renameSync(tmp, p.gitConfig);
    }
  } catch (e) {
    process.stderr.write(`[machine] github: git proxy wiring: ${(e as Error).message}\n`);
  }
  proxies = found;
  return found;
}

/**
 * The person's git name and email into the machine user's global git config (`<home>/.gitconfig`), so a commit
 * made here is theirs. Field by field: written where the config has none, or still has what this wrote before
 * (the person changed it on their computer). A value the person set on the machine themselves is left alone.
 * What this wrote is remembered beside the GitHub wiring. Returns the fields it wrote.
 */
export function applyGitIdentity(home: string, identity: GitIdentity | undefined): Array<"name" | "email"> {
  if (!identity) return [];
  const env = { ...process.env, HOME: home, GIT_TERMINAL_PROMPT: "0" };
  for (const k of Object.keys(env)) if (/^GIT_CONFIG_/.test(k) || k === "XDG_CONFIG_HOME") delete (env as Record<string, string | undefined>)[k];
  const git = (args: string[]) => {
    try {
      const r = Bun.spawnSync(["git", "config", "--global", ...args], { env, stdout: "pipe", stderr: "ignore" });
      return { ok: r.exitCode === 0, out: r.stdout.toString().replace(/\r?\n$/, "") };
    } catch {
      return { ok: false, out: "" };
    }
  };
  const mark = join(githubPaths(home).dir, "identity.json");
  let wrote: GitIdentity = {};
  try {
    wrote = cleanGitIdentity(JSON.parse(readFileSync(mark, "utf8"))) ?? {};
  } catch {}
  const done: Array<"name" | "email"> = [];
  for (const field of ["name", "email"] as const) {
    const want = identity[field];
    if (!want) continue;
    const has = git(["--get", `user.${field}`]).out;
    if (has === want) {
      // Already theirs: remembered as ours only when this wrote it.
      continue;
    }
    if (has && has !== wrote[field]) continue; // the person's own, set here
    if (!git([`user.${field}`, want]).ok) continue;
    wrote[field] = want;
    done.push(field);
  }
  if (done.length) {
    try {
      mkdirSync(githubPaths(home).dir, { recursive: true });
      writeFileSync(mark, `${JSON.stringify(wrote)}\n`, { mode: 0o600 });
    } catch {}
  }
  return done;
}

// Only the machine agent wires itself; a test or tool that imports this file does not.
const wired = process.env.CLOUD_TS_MACHINE_ID ? installGithubWiring(process.env.CLOUD_TS_HOME ?? homedir()) : null;

type Cached = { cred: GithubTokenResult; at: number };
/** A refusal from the control plane, with what the GitHub card needs. */
class TokenRefused extends Error {
  constructor(
    message: string,
    readonly code: GithubErrorCode | undefined,
    readonly detail: GithubAccessDetail | undefined,
  ) {
    super(message);
  }
}

/**
 * The line git or gh prints when no credential serves a repo. A refusal the person can fix by
 * connecting GitHub reads like the current Cloud's (cmux-host github_cli.rs), so the chat page
 * shows its Connect GitHub card for it (webviews conversation/githubConnect.ts `refusalLine`).
 */
export function refusalLine(kind: "credential" | "gh", repo: string | null, e: Error): string {
  const r = e instanceof TokenRefused ? e : undefined;
  const tag =
    r?.code === "not_connected"
      ? "github.not_connected"
      : r?.code === "no_access"
        ? r.detail === "repo_not_granted"
          ? "policy.denied"
          : "policy.denied owner_not_connected"
        : null;
  const msg = e.message.replace(/\s+/g, " ").replace(/\.$/, "");
  if (!tag) return `cloud-ts: ${msg}`;
  return `cmux github ${kind}: ${repo ?? "-"}: ${tag.split(" ")[0]}: ${msg}. Next: Connect GitHub with \`cmux accounts github-connect\`, then run this again. [${tag}]`;
}
type Pending = { resolve: (c: GithubTokenResult) => void; reject: (e: Error) => void; timer: Timer };

// The promise form: a git run inside a chat's projected folder names a path this process serves itself
// (projection-nfs4.ts), and a synchronous lookup there held the thread its file server needs (cmux#76271).
const real = (p: string) => realpath(p).catch(() => p);

class GithubExt implements MachineExt {
  readonly ns = GITHUB_NS;
  private cache = new Map<string, Cached>(); // `${sessionId}|${repo}`
  private inflight = new Map<string, Promise<GithubTokenResult>>();
  private pending = new Map<string, Pending>();
  private server: ReturnType<typeof Bun.serve> | null = null;
  private paths: GithubPaths | null = wired;
  private api: MachineApi | null = null;
  /** The person's gh accounts by session; the last one synced is what gh has. */
  private accounts = new Map<string, { accounts: GithubAccount[]; at: number }>();
  private rewire: Timer | null = null;

  init(api: MachineApi) {
    this.api = api;
    try {
      this.paths ??= installGithubWiring(api.home);
      rmSync(this.paths.sock, { force: true });
      this.server = Bun.serve({
        unix: this.paths.sock,
        fetch: async (req) => {
          const f = new URLSearchParams(await req.text());
          try {
            return new Response(await this.local(f));
          } catch (e) {
            const op = f.get("op");
            const repo = op === "token" ? parseRepoPath(f.get("input")) : parseRepoPath(/^path=(.*)$/m.exec(f.get("input") ?? "")?.[1]);
            return new Response(`error=${refusalLine(op === "token" ? "gh" : "credential", repo, e as Error)}\n`);
          }
        },
      });
      chmodSync(this.paths.sock, 0o600);
      // The image writes its proxy's git config when the proxy listens, which can be after this process started.
      let runs = 0;
      this.rewire = setInterval(() => {
        wireGitProxies(api.home);
        if (++runs === 20 && this.rewire) {
          clearInterval(this.rewire);
          this.rewire = setInterval(() => wireGitProxies(api.home), 60_000);
          this.rewire.unref?.();
        }
      }, 3_000);
      this.rewire.unref?.();
    } catch (e) {
      // The machine still works without it; git and gh then fall back to what the machine has.
      process.stderr.write(`[machine] github wiring failed: ${(e as Error).message}\n`);
    }
  }

  /** One request from the helper or the gh wrapper. The answer is the script's stdout. */
  private async local(f: URLSearchParams): Promise<string> {
    const op = f.get("op");
    const input = f.get("input") ?? "";
    const sessionId = await this.sessionFor(f.get("session") ?? "", f.get("cwd") ?? "");
    if (op === "token") return (await this.credential(parseRepoPath(input), sessionId)).token;
    if (op === "hosts-get" || op === "hosts-erase") return op === "hosts-get" ? this.hostCredential(input) : "";
    // git's credential protocol: key=value lines.
    const attrs = new Map(
      input
        .split("\n")
        .map((l) => l.split(/=(.*)/s) as [string, string | undefined])
        .filter(([k, v]) => k && v !== undefined)
        .map(([k, v]) => [k, v!] as const),
    );
    const gh = githubOrigin();
    let path = attrs.get("path");
    // The machine's own git proxy in front of GitHub asks for the same repo under its own URL.
    let proxied = false;
    if (attrs.get("protocol") !== gh.protocol || attrs.get("host")?.toLowerCase() !== gh.host) {
      const via = proxies.find((x) => x.protocol === attrs.get("protocol") && x.host === attrs.get("host")?.toLowerCase() && (path ?? "").startsWith(x.prefix));
      if (!via) return "";
      path = path!.slice(via.prefix.length);
      proxied = true;
    }
    const repo = parseRepoPath(path);
    if (op === "erase") {
      // git says the credential was refused: never hand that one out again.
      this.cache.delete(`${sessionId ?? ""}|${repo ?? ""}`);
      return "";
    }
    if (op !== "get") return "";
    let c: GithubTokenResult;
    try {
      c = await this.credential(repo, sessionId);
    } catch (e) {
      // Nothing from the control plane (git ran outside the chat's folder, or no App covers the repo): the account
      // gh already has on this machine. Through the proxy, else nothing: its own helper serves a public repo.
      const mine = this.current().filter((a) => a.host === gh.host);
      const a = mine.find((x) => x.active) ?? mine[0];
      if (a) return `username=${GITHUB_TOKEN_USER}\npassword=${a.token}\n`;
      if (proxied) return "";
      throw e;
    }
    const expiry = c.expiresAt ? `password_expiry_utc=${Math.floor(c.expiresAt / 1000)}\n` : "";
    return `username=${GITHUB_TOKEN_USER}\npassword=${c.token}\n${expiry}`;
  }

  /** The session a git or gh run belongs to: named by its env, else the session whose folder holds its cwd. */
  private async sessionFor(named: string, cwd: string): Promise<string | undefined> {
    if (named) return named;
    if (!cwd || !this.api) return undefined;
    const here = await real(cwd);
    let best: { id: string; len: number } | undefined;
    for (const [id, s] of this.api.sessions) {
      const root = await real(s.cwd);
      if ((here === root || here.startsWith(`${root}/`)) && (!best || root.length > best.len)) best = { id, len: root.length };
    }
    return best?.id;
  }

  /** git's question for a host other than github.com: the synced account gh has for it. */
  private hostCredential(input: string): string {
    const host = /^host=(.*)$/m.exec(input)?.[1]?.toLowerCase();
    if (/^protocol=(.*)$/m.exec(input)?.[1] !== "https" || !host || host === githubOrigin().host) return "";
    const list = this.current().filter((a) => a.host === host);
    const a = list.find((x) => x.active) ?? list[0];
    return a ? `username=${a.user}\npassword=${a.token}\n` : "";
  }

  /** The accounts gh has: the session synced last. */
  private current(): GithubAccount[] {
    let best: { accounts: GithubAccount[]; at: number } | undefined;
    for (const v of this.accounts.values()) if (!best || v.at >= best.at) best = v;
    return best?.accounts ?? [];
  }

  /** Write (or delete) the machine user's gh hosts.yml to match `current()`. Never touches a gh folder this process did not write. */
  private writeGh() {
    const dir = (this.paths ?? githubPaths(this.api!.home)).ghConfigDir;
    const hosts = join(dir, "hosts.yml");
    const mark = join(dir, SYNCED_MARK);
    const ours = existsSync(mark) || !existsSync(hosts);
    const list = this.current();
    try {
      if (!ours) {
        if (list.length) process.stderr.write("[machine] github: a gh login of this machine is kept; the synced accounts are not written\n");
        return;
      }
      if (!list.length) {
        rmSync(hosts, { force: true });
        rmSync(mark, { force: true });
        return;
      }
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      chmodSync(dir, 0o700);
      // gh migrates a config without a version; ours is already the multi-account format.
      if (!existsSync(join(dir, "config.yml"))) writeFileSync(join(dir, "config.yml"), 'version: "1"\n', { mode: 0o600 });
      writeFileSync(mark, "the hosts.yml beside this file is the person's gh accounts, synced by cloud-ts\n", { mode: 0o600 });
      const tmp = `${hosts}.${process.pid}.tmp`;
      writeFileSync(tmp, hostsYaml(list), { mode: 0o600 });
      renameSync(tmp, hosts);
    } catch (e) {
      process.stderr.write(`[machine] github: gh accounts: ${(e as Error).message}\n`);
    }
  }

  private fresh(c: Cached): boolean {
    return c.cred.expiresAt ? c.cred.expiresAt - Date.now() > REFRESH_BEFORE_MS : Date.now() - c.at < LOGIN_CACHE_MS;
  }

  credential(repo: string | null, sessionId: string | undefined): Promise<GithubTokenResult> {
    const key = `${sessionId ?? ""}|${repo ?? ""}`;
    const have = this.cache.get(key);
    if (have && this.fresh(have)) return Promise.resolve(have.cred);
    let p = this.inflight.get(key);
    if (!p) {
      p = this.ask({ repo: repo ?? undefined, sessionId })
        .then((cred) => {
          this.cache.set(key, { cred, at: Date.now() });
          return cred;
        })
        .finally(() => this.inflight.delete(key));
      this.inflight.set(key, p);
    }
    return p;
  }

  private ask(body: GithubTokenRequest): Promise<GithubTokenResult> {
    const api = this.api;
    if (!api) return Promise.reject(new Error("the machine agent is not ready"));
    const id = newId("ghq");
    return new Promise<GithubTokenResult>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error("the control plane did not answer"));
      }, ASK_TIMEOUT_MS);
      this.pending.set(id, { resolve, reject, timer });
      api.send({ op: "ext", ns: GITHUB_NS, type: "token", id, body });
    });
  }

  handle(msg: Parameters<MachineExt["handle"]>[0], api: MachineApi) {
    switch (msg.type) {
      case "token.result": {
        const w = msg.id ? this.pending.get(msg.id) : undefined;
        if (!w) return;
        this.pending.delete(msg.id!);
        clearTimeout(w.timer);
        const b = (msg.body ?? {}) as Partial<GithubTokenResult & GithubTokenError>;
        if (typeof b.token === "string") w.resolve(b as GithubTokenResult);
        else w.reject(new TokenRefused(b.error ?? "no token", b.code, b.detail));
        return;
      }
      case "forget": {
        const b = (msg.body ?? {}) as GithubForget;
        for (const k of [...this.cache.keys()]) {
          const [s, r] = k.split("|");
          if ((b.sessionId === undefined || s === b.sessionId) && (b.repo === undefined || r === b.repo)) this.cache.delete(k);
        }
        if (b.sessionId !== undefined && !b.keepAccounts && b.repo === undefined) {
          this.accounts.delete(b.sessionId);
          this.writeGh();
        }
        return;
      }
      case "accounts": {
        const b = (msg.body ?? {}) as Partial<GithubAccountsSync>;
        if (typeof b.sessionId !== "string" || !Array.isArray(b.accounts)) return;
        const ok = b.accounts.filter(
          (a) => /^[A-Za-z0-9.-]+(:\d+)?$/.test(a.host) && /^[\w.-]+$/.test(a.user) && typeof a.token === "string" && a.token && !/\s/.test(a.token),
        );
        this.accounts.set(b.sessionId, { accounts: ok, at: Date.now() });
        this.writeGh();
        wireGitProxies(api.home);
        return;
      }
      case "identity": {
        applyGitIdentity(api.home, cleanGitIdentity(msg.body));
        return;
      }
      case "seal": {
        // A snapshot is next: no token of the person stays on disk or in this process.
        this.accounts.clear();
        this.cache.clear();
        this.writeGh();
        return api.reply(msg, {});
      }
      case "status": {
        const p = this.paths ?? githubPaths(api.home);
        wireGitProxies(api.home);
        const accounts: GithubAccountInfo[] = this.current().map(({ host, user, active }) => ({ host, user, active }));
        const body: GithubMachineStatus = { installed: !!this.server, binDir: p.binDir, sock: p.sock, cached: this.cache.size, ghConfigDir: p.ghConfigDir, accounts };
        return api.reply(msg, body);
      }
      default:
        if (msg.id) api.reply(msg, { error: `unknown github message ${msg.type}` });
    }
  }

  shutdown() {
    if (this.rewire) clearInterval(this.rewire);
    void this.server?.stop(true);
    if (this.paths) rmSync(this.paths.sock, { force: true });
    for (const w of this.pending.values()) clearTimeout(w.timer);
  }
}

export const github: MachineExt = new GithubExt();
