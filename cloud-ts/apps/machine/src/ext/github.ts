import { chmodSync, mkdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { newId } from "@cloud-ts/protocol";
import {
  GITHUB_ENV,
  GITHUB_NS,
  GITHUB_TOKEN_USER,
  type GithubForget,
  type GithubMachineStatus,
  type GithubTokenError,
  type GithubTokenRequest,
  type GithubTokenResult,
  parseRepoPath,
} from "../../../../packages/protocol/src/ext/github.ts";
import type { MachineApi, MachineExt } from "./types.ts";

// git and gh on the machine, with no GitHub secret on disk.
//
// git asks a credential helper, and gh runs through a wrapper; both are small shell scripts
// that ask this process over a unix socket. This process answers from memory, or asks the
// control plane over the machine link (Ext "token"), which mints a token for that one repo
// or hands back the login the person carried for the session. A cached token is dropped
// while it still has ten minutes left, so every git or gh run starts with a live one.
//
// The wiring is this process's own environment (PATH and GIT_CONFIG_*), set when the module
// loads, before any harness, terminal or exec is spawned. See the env contract in
// packages/protocol/src/ext/github.ts.

const REFRESH_BEFORE_MS = 10 * 60_000; // ask again when an App token has less life than this
const LOGIN_CACHE_MS = 5 * 60_000; // a carried login has no expiry: re-check with the control plane this often
const ASK_TIMEOUT_MS = 30_000;
const HELPER = "git-credential-cloud-ts";

export type GithubPaths = { dir: string; binDir: string; helper: string; gh: string; sock: string };

export function githubPaths(home: string): GithubPaths {
  const dir = join(home, ".cloud-ts", "github");
  const binDir = join(dir, "bin");
  let sock = join(dir, "agent.sock");
  // A unix socket path is limited to about 100 bytes.
  if (Buffer.byteLength(sock) > 96) sock = join(tmpdir(), `cloud-ts-gh-${Bun.hash(home).toString(36)}.sock`);
  return { dir, binDir, helper: join(binDir, HELPER), gh: join(binDir, "gh"), sock };
}

const shQuote = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;

function helperScript(sock: string) {
  return `#!/bin/sh
# cloud-ts: git credential helper ("get", "store", "erase") and token client ("token [owner/name]").
# It asks the machine agent, which asks the control plane for a short-lived token. No secret is stored.
sock="\${${GITHUB_ENV.sock}:-${sock}}"
ask() {
  curl -sS --max-time 40 --unix-socket "$sock" \\
    --data-urlencode "op=$1" --data-urlencode "input=$2" \\
    --data-urlencode "cwd=$PWD" --data-urlencode "session=\${${GITHUB_ENV.session}:-}" \\
    http://cloud-ts/github 2>/dev/null
}
case "$1" in
  get|erase) out=$(ask "$1" "$(cat)") || exit 0 ;;
  token) out=$(ask token "$2") || { echo "cloud-ts: the machine agent did not answer" >&2; exit 1; } ;;
  *) exit 0 ;;
esac
case "$out" in
  error=*)
    echo "cloud-ts: \${out#error=}" >&2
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
old_ifs=$IFS
IFS=:
for d in $PATH; do
  [ "$d" = "$self_dir" ] && continue
  if [ -x "$d/gh" ]; then real="$d/gh"; break; fi
done
IFS=$old_ifs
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
  url=$(git remote get-url origin 2>/dev/null)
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
  // git reads GIT_CONFIG_KEY_<n>/VALUE_<n> after every config file, so this helper runs after
  // any the machine already has: a credential the person set up themselves wins.
  const helper = /^[\w./-]+$/.test(p.helper) ? p.helper : shQuote(p.helper);
  let n = Number(env.GIT_CONFIG_COUNT ?? 0) || 0;
  const already = Array.from({ length: n }, (_, i) => env[`GIT_CONFIG_VALUE_${i}`]).includes(helper);
  if (!already) {
    for (const [k, v] of [
      ["credential.https://github.com.helper", helper],
      ["credential.https://github.com.useHttpPath", "true"],
    ] as const) {
      env[`GIT_CONFIG_KEY_${n}`] = k;
      env[`GIT_CONFIG_VALUE_${n}`] = v;
      n++;
    }
    env.GIT_CONFIG_COUNT = String(n);
  }
  return p;
}

// Only the machine agent wires itself; a test or tool that imports this file does not.
const wired = process.env.CLOUD_TS_MACHINE_ID ? installGithubWiring(process.env.CLOUD_TS_HOME ?? homedir()) : null;

type Cached = { cred: GithubTokenResult; at: number };
type Pending = { resolve: (c: GithubTokenResult) => void; reject: (e: Error) => void; timer: Timer };

const real = (p: string) => {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
};

class GithubExt implements MachineExt {
  readonly ns = GITHUB_NS;
  private cache = new Map<string, Cached>(); // `${sessionId}|${repo}`
  private inflight = new Map<string, Promise<GithubTokenResult>>();
  private pending = new Map<string, Pending>();
  private server: ReturnType<typeof Bun.serve> | null = null;
  private paths: GithubPaths | null = wired;
  private api: MachineApi | null = null;

  init(api: MachineApi) {
    this.api = api;
    try {
      this.paths ??= installGithubWiring(api.home);
      rmSync(this.paths.sock, { force: true });
      this.server = Bun.serve({
        unix: this.paths.sock,
        fetch: async (req) => {
          try {
            return new Response(await this.local(new URLSearchParams(await req.text())));
          } catch (e) {
            return new Response(`error=${(e as Error).message.replace(/\s+/g, " ")}\n`);
          }
        },
      });
      chmodSync(this.paths.sock, 0o600);
    } catch (e) {
      // The machine still works without it; git and gh then fall back to what the machine has.
      process.stderr.write(`[machine] github wiring failed: ${(e as Error).message}\n`);
    }
  }

  /** One request from the helper or the gh wrapper. The answer is the script's stdout. */
  private async local(f: URLSearchParams): Promise<string> {
    const op = f.get("op");
    const input = f.get("input") ?? "";
    const sessionId = this.sessionFor(f.get("session") ?? "", f.get("cwd") ?? "");
    if (op === "token") return (await this.credential(parseRepoPath(input), sessionId)).token;
    // git's credential protocol: key=value lines.
    const attrs = new Map(
      input
        .split("\n")
        .map((l) => l.split(/=(.*)/s) as [string, string | undefined])
        .filter(([k, v]) => k && v !== undefined)
        .map(([k, v]) => [k, v!] as const),
    );
    if (attrs.get("protocol") !== "https" || attrs.get("host") !== "github.com") return "";
    const repo = parseRepoPath(attrs.get("path"));
    if (op === "erase") {
      // git says the credential was refused: never hand that one out again.
      this.cache.delete(`${sessionId ?? ""}|${repo ?? ""}`);
      return "";
    }
    if (op !== "get") return "";
    const c = await this.credential(repo, sessionId);
    const expiry = c.expiresAt ? `password_expiry_utc=${Math.floor(c.expiresAt / 1000)}\n` : "";
    return `username=${GITHUB_TOKEN_USER}\npassword=${c.token}\n${expiry}`;
  }

  /** The session a git or gh run belongs to: named by its env, else the session whose folder holds its cwd. */
  private sessionFor(named: string, cwd: string): string | undefined {
    if (named) return named;
    if (!cwd || !this.api) return undefined;
    const here = real(cwd);
    let best: { id: string; len: number } | undefined;
    for (const [id, s] of this.api.sessions) {
      const root = real(s.cwd);
      if ((here === root || here.startsWith(`${root}/`)) && (!best || root.length > best.len)) best = { id, len: root.length };
    }
    return best?.id;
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
        else w.reject(new Error(b.error ?? "no token"));
        return;
      }
      case "forget": {
        const b = (msg.body ?? {}) as GithubForget;
        for (const k of [...this.cache.keys()]) {
          const [s, r] = k.split("|");
          if ((b.sessionId === undefined || s === b.sessionId) && (b.repo === undefined || r === b.repo)) this.cache.delete(k);
        }
        return;
      }
      case "status": {
        const p = this.paths ?? githubPaths(api.home);
        const body: GithubMachineStatus = { installed: !!this.server, binDir: p.binDir, sock: p.sock, cached: this.cache.size };
        return api.reply(msg, body);
      }
      default:
        if (msg.id) api.reply(msg, { error: `unknown github message ${msg.type}` });
    }
  }

  shutdown() {
    void this.server?.stop(true);
    if (this.paths) rmSync(this.paths.sock, { force: true });
    for (const w of this.pending.values()) clearTimeout(w.timer);
  }
}

export const github: MachineExt = new GithubExt();
