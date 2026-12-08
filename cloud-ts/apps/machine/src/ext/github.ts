import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { newId } from "@cloud-ts/protocol";
import {
  GITHUB_ENV,
  GITHUB_NS,
  GITHUB_PROXY_PLACEHOLDER_TOKEN,
  GITHUB_TOKEN_USER,
  type GitIdentity,
  type GithubAccessDetail,
  type GithubAccountInfo,
  type GithubErrorCode,
  type GithubForget,
  type GithubMachineStatus,
  type GithubProxyRequest,
  type GithubProxyResponse,
  type GithubProxySession,
  type GithubTokenError,
  type GithubTokenRequest,
  type GithubTokenResult,
  cleanGitIdentity,
  parseRepoPath,
} from "@cloud-ts/protocol/ext/github";
import type { MachineApi, MachineExt } from "./types.ts";

// git and gh on the machine, with ZERO static tokens on disk (`hosts.yml` is never written)
// and ZERO static boot-time `$GIT_TOKEN` / `$GH_TOKEN` reliance (zero expiry failures on
// multi-day/week sessions).
//
// Four modes of operation, all per-request and zero-disk-secret:
//   1. Transparent Network-Boundary Egress (`CLOUD_TS_GITHUB_TRANSPARENT_EGRESS=1`): Freestyle
//      Outbound TLS rules steer `https://github.com` and `https://api.github.com` directly through
//      PlatformEdge — git connects directly with no blanket insteadOf rewrite and gh passes only a
//      non-secret sentinel token (`cmux-egress-proxy`), while any active Mac proxy sessions get
//      per-repo insteadOf rewrites for clean coexistence.
//   2. PlatformEdge loopback (`CLOUD_TS_GITHUB_EDGE_URL`): routes git smart-HTTP and gh REST/GraphQL
//      through the local loopback proxy straight to PlatformEdge (`GitHubEgress` +
//      `GitHubApiEgress`) with zero GitHub tokens in the VM.
//   3. Mac Reverse Proxy (`proxy.session`): starts a local loopback HTTP proxy (`127.0.0.1:<port>`),
//      configures `url.http://127.0.0.1:<port>/git/github.com/.insteadOf = https://github.com/`
//      (or per-repo rewrites when coexisting with transparent egress) and routes `gh` through it,
//      relaying `proxy.request` / `proxy.response` over the control plane to the person's Mac —
//      ZERO tokens in the VM or control plane.
//   4. Control-plane App tokens: `git-credential-cloud-ts` and the `gh` wrapper ask this process
//      over a unix socket on every operation; short-lived repo-scoped App tokens are refreshed
//      in memory before expiry (10-minute margin) and never written to disk.

const REFRESH_BEFORE_MS = 10 * 60_000;
const LOGIN_CACHE_MS = 5 * 60_000;
const ASK_TIMEOUT_MS = 30_000;
const PROXY_TIMEOUT_MS = 65_000;
const HELPER = "git-credential-cloud-ts";

export type GithubPaths = { dir: string; binDir: string; helper: string; gh: string; sock: string; ghConfigDir: string; gitConfig: string };

export function githubPaths(home: string): GithubPaths {
  const dir = join(home, ".cloud-ts", "github");
  const binDir = join(dir, "bin");
  let sock = join(dir, "agent.sock");
  if (Buffer.byteLength(sock) > 96) sock = join(tmpdir(), `cloud-ts-gh-${Bun.hash(home).toString(36)}.sock`);
  return { dir, binDir, helper: join(binDir, HELPER), gh: join(binDir, "gh"), sock, ghConfigDir: join(home, ".config", "gh"), gitConfig: join(dir, "gitconfig") };
}

/** Legacy marker beside hosts.yml (used only to clean up any previously synced file; tokens are NEVER written to disk). */
const SYNCED_MARK = ".cloud-ts-synced";

const shQuote = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;

function helperScript(sock: string) {
  return `#!/bin/sh
# cloud-ts: git credential helper ("get", "store", "erase") and token/proxy client ("token [owner/name]").
# Asks the machine agent per request. Zero secrets are stored on disk.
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
# cloud-ts: runs the real gh with a fresh per-request token or through the local zero-token GitHub proxy.
self_dir=$(cd "$(dirname "$0")" && pwd)
real=
rest=
old_ifs=$IFS
IFS=:
for d in $PATH; do
  [ "$d" = "$self_dir" ] || [ "$d" = "/opt/cmux/github/bin" ] && continue
  rest="\${rest:+$rest:}$d"
  if [ -z "$real" ] && [ -x "$d/gh" ]; then real="$d/gh"; fi
done
IFS=$old_ifs
PATH=$rest
export PATH
if [ -z "$real" ]; then
  echo "cloud-ts: gh is not installed on this machine" >&2
  exit 127
fi
# A token or gh login the person explicitly set up on this machine wins.
# Treat our own non-secret transparent-egress sentinel as a placeholder so Mac proxy sessions
# can still intercept their scoped repos cleanly.
if [ -n "\${GH_TOKEN:-}" ] && [ "\${GH_TOKEN}" != "${GITHUB_PROXY_PLACEHOLDER_TOKEN}" ]; then exec "$real" "$@"; fi
if [ -n "\${GITHUB_TOKEN:-}" ]; then exec "$real" "$@"; fi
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
  url=$(git config --get remote.origin.url 2>/dev/null)
  case "$url" in
    https://github.com/*) repo=\${url#https://github.com/} ;;
    git@github.com:*) repo=\${url#git@github.com:} ;;
    ssh://git@github.com/*) repo=\${url#ssh://git@github.com/} ;;
  esac
fi
repo=\${repo#https://github.com/}
repo=\${repo#github.com/}
ans=$("$self_dir/${HELPER}" token "$repo")
case "$ans" in
  transparent=*)
    # Transparent network-boundary egress: pass only the non-secret placeholder sentinel so real
    # gh passes its local auth check while talking natively to https://api.github.com through TLS.
    GH_TOKEN="${GITHUB_PROXY_PLACEHOLDER_TOKEN}" exec "$real" "$@" ;;
  proxy=*)
    # Keep GH_TOKEN unset for legacy/Mac loopback proxy mode (verified by github-security tests).
    unset GH_TOKEN
    proxy_url="\${ans#proxy=}"
    export CLOUD_TS_GITHUB_PROXY_URL="$proxy_url"
    export GITHUB_API_URL="\${proxy_url}/api"
    # Zero tokens in env: route gh api paths straight through the local loopback proxy.
    if [ "\${1:-}" = "api" ]; then
      shift
      set -- api "$@"
      rewritten=0
      skip=0
      out_args=""
      i=0
      for arg in "$@"; do
        i=$((i + 1))
        if [ "$i" -eq 1 ]; then continue; fi
        if [ "$skip" -eq 1 ]; then
          skip=0
          continue
        fi
        case "$arg" in
          -H|--header|-X|--method|-f|--raw-field|-F|--field|-q|--jq|-t|--template|--hostname|--input|--cache|--preview)
            skip=1 ;;
          -*) ;;
          http://*|https://*)
            rewritten=1 ;;
          *)
            if [ "$rewritten" -eq 0 ]; then
              rewritten=1
              clean="\${arg#/}"
              if [ "$clean" = "graphql" ] && [ -n "$repo" ]; then
                clean="repos/\${repo%.git}/graphql"
              fi
              out_args="$clean"
            fi ;;
        esac
      done
      if [ -n "$out_args" ]; then
        # Rebuild args replacing the first positional endpoint with the loopback proxy URL.
        replaced=0
        skip=0
        first=1
        for arg in "$@"; do
          if [ "$first" -eq 1 ]; then
            first=0
            set -- "$arg"
            continue
          fi
          if [ "$skip" -eq 1 ]; then
            skip=0
            set -- "$@" "$arg"
            continue
          fi
          case "$arg" in
            -H|--header|-X|--method|-f|--raw-field|-F|--field|-q|--jq|-t|--template|--hostname|--input|--cache|--preview)
              skip=1
              set -- "$@" "$arg" ;;
            -*)
              set -- "$@" "$arg" ;;
            http://*|https://*)
              replaced=1
              set -- "$@" "$arg" ;;
            *)
              if [ "$replaced" -eq 0 ]; then
                replaced=1
                set -- "$@" "\${proxy_url}/api/\${out_args}"
              else
                set -- "$@" "$arg"
              fi ;;
          esac
        done
      fi
    fi
    exec "$real" "$@" ;;
  ?*)
    GH_TOKEN="$ans" exec "$real" "$@" ;;
esac
exec "$real" "$@"
`;
}

/**
 * The GitHub git talks to: github.com, or the control plane's own (CLOUD_TS_GITHUB_WEB_URL).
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

/** PlatformEdge configuration when the VM routes GitHub traffic straight through PlatformEdge (`GitHubEgress` + `GitHubApiEgress`). */
export function platformEdgeConfig(env: Record<string, string | undefined> = process.env): { gitBase: string; apiBase: string; authHeader?: string } | null {
  const base = env[GITHUB_ENV.edgeUrl]?.trim();
  const gitBase = (env.CLOUD_TS_GITHUB_GIT_EDGE_URL?.trim() || (base ? `${base.replace(/\/+$/, "")}/git` : "")).replace(/\/+$/, "");
  const apiBase = (env.CLOUD_TS_GITHUB_API_EDGE_URL?.trim() || (base ? `${base.replace(/\/+$/, "")}/api` : "")).replace(/\/+$/, "");
  if (!gitBase && !apiBase) return null;
  const auth = env.CLOUD_TS_GITHUB_EDGE_AUTH?.trim();
  return { gitBase: gitBase || apiBase, apiBase: apiBase || gitBase, ...(auth ? { authHeader: auth } : {}) };
}

/** Whether transparent network-boundary GitHub egress (`CLOUD_TS_GITHUB_TRANSPARENT_EGRESS`) is enabled in `env`. */
export function isTransparentEgressEnv(env: Record<string, string | undefined> = process.env): boolean {
  const v = env[GITHUB_ENV.transparentEgress]?.trim().toLowerCase();
  return v === "1" || v === "true" || v === "on";
}

/**
 * Keeps the non-secret `GH_TOKEN` sentinel populated on `env` under transparent network-boundary
 * egress so interactive login shells / Cloud terminals (where `/etc/profile.d` may prepend the
 * base image's `/opt/cmux/github/bin/gh` ahead of `~/.cloud-ts/github/bin`) bypass the legacy
 * `cmux github gh --auto` token minter and talk natively to `https://api.github.com` through TLS.
 */
export function syncTransparentGhTokenEnv(env: Record<string, string | undefined>, enabled: boolean): void {
  if (enabled) {
    if (!env.GH_TOKEN && !env.GITHUB_TOKEN) env.GH_TOKEN = GITHUB_PROXY_PLACEHOLDER_TOKEN;
    return;
  }
  if (env.GH_TOKEN === GITHUB_PROXY_PLACEHOLDER_TOKEN) delete env.GH_TOKEN;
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
  env.GH_CONFIG_DIR = p.ghConfigDir;
  syncTransparentGhTokenEnv(env, isTransparentEgressEnv(env));
  const helper = helperCommand(p);
  let n = Number(env.GIT_CONFIG_COUNT ?? 0) || 0;
  const already = Array.from({ length: n }, (_, i) => env[`GIT_CONFIG_VALUE_${i}`]).includes(helper);
  if (!already) {
    if (!existsSync(p.gitConfig)) writeFileSync(p.gitConfig, "");
    for (const [k, v] of [
      [`credential.${githubOrigin(env).origin}.helper`, helper],
      [`credential.${githubOrigin(env).origin}.useHttpPath`, "true"],
      ["credential.helper", `${helper} --hosts`],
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

export type GitProxy = { origin: string; protocol: string; host: string; prefix: string; helpers: string[] };

let proxies: GitProxy[] = [];
/** Active loopback proxy origin (`http://127.0.0.1:<port>`) when Mac proxy or PlatformEdge is active. */
let activeLoopbackProxyOrigin: string | null = null;
/** When non-null (transparent egress + Mac proxy coexistence), rewrite ONLY these repos through loopback. */
let activeLoopbackProxyRepos: string[] | null = null;

const LOOPBACK = /^(127(\.\d{1,3}){3}|localhost|\[::1\])$/;

function isLoopbackUrl(raw: string | undefined): boolean {
  if (!raw?.trim()) return false;
  try {
    return LOOPBACK.test(new URL(raw.trim()).hostname);
  } catch {
    return false;
  }
}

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
 * Rewrites `p.gitConfig`:
 * - Points git's credential question for external machine git-cache proxies at our helper first.
 * - When Mac proxy or PlatformEdge loopback proxy is active (`activeLoopbackProxyOrigin`):
 *   - If `scopedRepos` is non-null (transparent egress coexisting with Mac reverse proxy), writes
 *     per-repo `insteadOf` rewrites ONLY for those Mac-proxy repos (both with and without `.git`),
 *     leaving all other repos going directly to `https://github.com/` over the TLS boundary.
 *   - Otherwise writes a blanket `url.http://127.0.0.1:<port>/git/github.com/.insteadOf = https://github.com/`
 *     (and `githubOrigin().origin/` when custom).
 */
export function wireGitProxies(
  home: string,
  env: Record<string, string | undefined> = process.env,
  loopbackProxyOrigin: string | null = activeLoopbackProxyOrigin,
  scopedRepos: string[] | null = activeLoopbackProxyRepos,
): GitProxy[] {
  const p = githubPaths(home);
  const found = findGitProxies(home, env);
  let text = "";
  for (const x of found) {
    text += `[credential ${gitValue(x.origin)}]\n\thelper =\n\thelper = ${gitValue(helperCommand(p))}\n`;
    for (const h of x.helpers) text += `\thelper = ${gitValue(h)}\n`;
    text += "\tuseHttpPath = true\n";
  }
  if (loopbackProxyOrigin) {
    const origin = githubOrigin(env).origin;
    if (scopedRepos !== null) {
      for (const raw of scopedRepos) {
        const repo = parseRepoPath(raw);
        if (!repo) continue;
        text += `[url ${gitValue(`${loopbackProxyOrigin}/git/github.com/${repo}.git`)}]\n`;
        text += `\tinsteadOf = ${gitValue(`https://github.com/${repo}.git`)}\n`;
        if (origin !== "https://github.com") {
          text += `\tinsteadOf = ${gitValue(`${origin}/${repo}.git`)}\n`;
        }
        text += `[url ${gitValue(`${loopbackProxyOrigin}/git/github.com/${repo}`)}]\n`;
        text += `\tinsteadOf = ${gitValue(`https://github.com/${repo}`)}\n`;
        if (origin !== "https://github.com") {
          text += `\tinsteadOf = ${gitValue(`${origin}/${repo}`)}\n`;
        }
      }
    } else {
      text += `[url ${gitValue(`${loopbackProxyOrigin}/git/github.com/`)}]\n`;
      text += `\tinsteadOf = ${gitValue("https://github.com/")}\n`;
      if (origin !== "https://github.com") {
        text += `\tinsteadOf = ${gitValue(`${origin}/`)}\n`;
      }
    }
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
    if (has === want) continue;
    if (has && has !== wrote[field]) continue;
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
class TokenRefused extends Error {
  constructor(
    message: string,
    readonly code: GithubErrorCode | undefined,
    readonly detail: GithubAccessDetail | undefined,
  ) {
    super(message);
  }
}

export function refusalLine(kind: "credential" | "gh", repo: string | null, e: Error): string {
  const r = e instanceof TokenRefused ? e : undefined;
  const tag =
    r?.code === "not_connected"
      ? "github.not_connected"
      : r?.code === "no_access"
        ? r.detail === "repo_not_granted" || r.detail === "policy_denied"
          ? "policy.denied"
          : "policy.denied owner_not_connected"
        : null;
  const msg = e.message.replace(/\s+/g, " ").replace(/\.$/, "");
  if (!tag) return `cloud-ts: ${msg}`;
  return `cmux github ${kind}: ${repo ?? "-"}: ${tag.split(" ")[0]}: ${msg}. Next: Connect GitHub with \`cmux accounts github-connect\`, then run this again. [${tag}]`;
}

type Pending = { resolve: (c: GithubTokenResult) => void; reject: (e: Error) => void; timer: Timer };
type PendingProxy = { resolve: (r: GithubProxyResponse) => void; reject: (e: Error) => void; timer: Timer };

const real = (p: string) => {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
};

const STRIP_EDGE_RES_HEADERS = new Set(["authorization", "cookie", "set-cookie", "www-authenticate", "transfer-encoding", "connection", "keep-alive"]);

class GithubExt implements MachineExt {
  readonly ns = GITHUB_NS;
  private cache = new Map<string, Cached>(); // `${sessionId}|${repo}`
  private inflight = new Map<string, Promise<GithubTokenResult>>();
  private pending = new Map<string, Pending>();
  private pendingProxy = new Map<string, PendingProxy>();
  private server: ReturnType<typeof Bun.serve> | null = null;
  private proxyServer: ReturnType<typeof Bun.serve> | null = null;
  private paths: GithubPaths | null = wired;
  private api: MachineApi | null = null;
  /** Active zero-token Mac reverse proxy sessions (sessionId -> non-secret metadata). */
  private proxySessions = new Map<string, { repo: string | null; user: string; host: string }>();
  /** Set true if this VM predates PlatformEdge TLS rules (401 auth.unauthenticated from edge). */
  private edgeDisabled = false;
  private edgeProbeStarted = false;
  private rewire: Timer | null = null;

  private activeEdge(): { gitBase: string; apiBase: string; authHeader?: string } | null {
    return this.edgeDisabled ? null : platformEdgeConfig();
  }

  private transparentEgressEnabled(env: Record<string, string | undefined> = process.env): boolean {
    return !this.edgeDisabled && isTransparentEgressEnv(env);
  }

  private scopedProxyRepos(): string[] | null {
    if (!this.transparentEgressEnabled()) return null;
    return [...new Set([...this.proxySessions.values()].map((ps) => ps.repo).filter((r): r is string => !!r))];
  }

  /** Re-evaluates PlatformEdge/proxy wiring after late boot.json env population. */
  syncEnv() {
    this.syncProxyWiring();
    this.maybeProbePlatformEdge();
  }

  private maybeProbePlatformEdge() {
    if (this.edgeProbeStarted || this.edgeDisabled) return;
    const edge = this.activeEdge();
    const transparent = this.transparentEgressEnabled();
    if (!edge && !transparent) return;
    let probeUrl: string;
    const explicitProbe = process.env.CLOUD_TS_GITHUB_PROBE_URL?.trim();
    if (explicitProbe) {
      probeUrl = explicitProbe;
    } else if (edge) {
      try {
        const u = new URL(edge.gitBase || edge.apiBase);
        if (u.protocol !== "https:" || LOOPBACK.test(u.hostname)) return;
        probeUrl = `${u.origin}/v1/cloud/machine-identity`;
      } catch {
        return;
      }
    } else {
      if (
        isLoopbackUrl(process.env.CLOUD_TS_GITHUB_WEB_URL) ||
        isLoopbackUrl(process.env.CLOUD_TS_GITHUB_API_URL) ||
        isLoopbackUrl(process.env.CLOUD_TS_CONTROL)
      ) {
        return;
      }
      probeUrl = "https://platform.cmux.internal/v1/cloud/machine-identity";
    }
    this.edgeProbeStarted = true;
    const headers = new Headers();
    if (edge?.authHeader) headers.set("authorization", edge.authHeader);
    void fetch(probeUrl, { method: "GET", headers, redirect: "manual" })
      .then(async (res) => {
        if (res.status !== 401) return;
        const text = await res.text().catch(() => "");
        if (text.includes("auth.unauthenticated")) {
          this.edgeDisabled = true;
          this.syncProxyWiring();
        }
      })
      .catch(() => {});
  }

  init(api: MachineApi) {
    this.api = api;
    try {
      this.paths ??= installGithubWiring(api.home);
      // Clean up any legacy synced hosts.yml on boot: tokens are NEVER written to disk.
      this.cleanLegacySyncedGh();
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
      // If PlatformEdge is already configured on this machine, start the loopback proxy immediately.
      this.syncEnv();
      let runs = 0;
      this.rewire = setInterval(() => {
        this.syncEnv();
        if (++runs === 20 && this.rewire) {
          clearInterval(this.rewire);
          this.rewire = setInterval(() => this.syncEnv(), 60_000);
          this.rewire.unref?.();
        }
      }, 3_000);
      this.rewire.unref?.();
    } catch (e) {
      process.stderr.write(`[machine] github wiring failed: ${(e as Error).message}\n`);
    }
  }

  /** Removes any legacy cloud-ts-synced hosts.yml (never touches a user's own manual gh login). */
  private cleanLegacySyncedGh() {
    const dir = (this.paths ?? (this.api ? githubPaths(this.api.home) : null))?.ghConfigDir;
    if (!dir) return;
    const hosts = join(dir, "hosts.yml");
    const mark = join(dir, SYNCED_MARK);
    try {
      if (existsSync(mark)) {
        rmSync(hosts, { force: true });
        rmSync(mark, { force: true });
      }
    } catch {}
  }

  /** Ensures the local loopback HTTP proxy (`127.0.0.1:<port>`) is running and wired in `p.gitConfig`. */
  private ensureLoopbackProxy(): string {
    if (!this.proxyServer) {
      this.proxyServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch: (req) => this.handleLoopbackHttp(req),
      });
    }
    const origin = `http://127.0.0.1:${this.proxyServer.port}`;
    const scopedRepos = this.scopedProxyRepos();
    activeLoopbackProxyOrigin = origin;
    activeLoopbackProxyRepos = scopedRepos;
    if (this.api) wireGitProxies(this.api.home, process.env, origin, scopedRepos);
    return origin;
  }

  /** Updates git config to enable or disable loopback proxy rewrite based on active sessions / PlatformEdge. */
  private syncProxyWiring() {
    const transparent = this.transparentEgressEnabled();
    syncTransparentGhTokenEnv(process.env, transparent);
    const needProxy = this.proxySessions.size > 0 || (!transparent && !!this.activeEdge());
    if (needProxy) {
      this.ensureLoopbackProxy();
    } else {
      activeLoopbackProxyOrigin = null;
      activeLoopbackProxyRepos = null;
      if (this.api) wireGitProxies(this.api.home, process.env, null, null);
    }
  }

  /** Handles one local HTTP request to `http://127.0.0.1:<port>/git/github.com/...` or `/api/...`. */
  private async handleLoopbackHttp(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const edge = this.activeEdge();

    // 1. Git smart-HTTP: /git/github.com/<owner>/<name>(.git)?/(info/refs|git-upload-pack|git-receive-pack)
    const gitMatch = /^\/git\/github\.com(\/.*)$/.exec(url.pathname);
    if (gitMatch) {
      const gitPath = gitMatch[1]!;
      const repo = parseRepoPath(gitPath);
      if (!repo) return new Response("invalid repository path", { status: 403 });
      // Check active Mac reverse proxy session first: the control plane already enforced App-first
      // precedence and only populates proxySessions when the session explicitly uses the Mac proxy.
      const sessionId = this.proxySessionForRepo(repo, req.headers.get("x-cmux-github-session") ?? undefined);
      if (sessionId) {
        return this.relayViaControlPlane({
          id: newId("ghp"),
          sessionId,
          repo,
          kind: "git",
          method: req.method,
          path: gitPath,
          query: url.search.replace(/^\?/, ""),
          headers: this.collectHeaders(req.headers),
          ...(req.method !== "GET" && req.method !== "HEAD" ? { bodyBase64: Buffer.from(await req.arrayBuffer()).toString("base64") } : {}),
        });
      }
      if (edge && !this.transparentEgressEnabled()) {
        return this.forwardToPlatformEdge(`${edge.gitBase}${gitPath}${url.search}`, req, edge.authHeader);
      }
      if (this.transparentEgressEnabled()) {
        return this.forwardToPlatformEdge(`${githubOrigin().origin}${gitPath}${url.search}`, req);
      }
      return new Response(`repository ${repo} is not allowed for this proxy session`, { status: 403 });
    }

    // 2. GitHub REST/GraphQL API: /api/... (also strips optional /v3 prefix)
    if (url.pathname === "/api" || url.pathname.startsWith("/api/")) {
      let apiPath = url.pathname.slice("/api".length) || "/";
      if (apiPath.startsWith("/v3/")) apiPath = apiPath.slice("/v3".length);
      const headerSession = req.headers.get("x-cmux-github-session") ?? undefined;
      const headerRepo = parseRepoPath(req.headers.get("x-cmux-github-repo"));
      const pathRepo = apiPath.startsWith("/repos/") ? parseRepoPath(apiPath.slice("/repos/".length)) : null;
      const sessionId = this.proxySessionForRepo(pathRepo ?? headerRepo, headerSession);
      if (sessionId) {
        const sessionMeta = this.proxySessions.get(sessionId);
        const repo = pathRepo ?? headerRepo ?? sessionMeta?.repo ?? "";
        return this.relayViaControlPlane({
          id: newId("ghp"),
          sessionId,
          repo,
          kind: "api",
          method: req.method,
          path: apiPath,
          query: url.search.replace(/^\?/, ""),
          headers: this.collectHeaders(req.headers),
          ...(req.method !== "GET" && req.method !== "HEAD" ? { bodyBase64: Buffer.from(await req.arrayBuffer()).toString("base64") } : {}),
        });
      }
      if (edge && !this.transparentEgressEnabled()) {
        return this.forwardToPlatformEdge(`${edge.apiBase}${apiPath}${url.search}`, req, edge.authHeader);
      }
      if (this.transparentEgressEnabled()) {
        const apiBase = (process.env.CLOUD_TS_GITHUB_API_URL ?? "https://api.github.com").replace(/\/+$/, "");
        return this.forwardToPlatformEdge(`${apiBase}${apiPath}${url.search}`, req);
      }
      return new Response("no active Mac GitHub proxy session", { status: 403 });
    }

    return new Response("not found", { status: 404 });
  }

  private collectHeaders(headers: Headers): Record<string, string> {
    const out: Record<string, string> = {};
    headers.forEach((v, k) => {
      const lk = k.toLowerCase();
      if (lk === "host" || lk === "authorization" || lk === "cookie" || lk === "connection" || lk === "content-length") return;
      out[lk] = v;
    });
    return out;
  }

  /** Finds the active Mac proxy session matching `repo` (or explicit `sessionId`). */
  private proxySessionForRepo(repo: string | null, preferredSessionId?: string): string | undefined {
    if (preferredSessionId && this.proxySessions.has(preferredSessionId)) return preferredSessionId;
    if (repo) {
      const lower = repo.toLowerCase();
      for (const [sid, ps] of this.proxySessions) {
        if (ps.repo && ps.repo.toLowerCase() === lower) return sid;
      }
      return undefined;
    }
    // Fallback when API path is e.g. /user/keys (no repo in path): pick the sole active proxy session so Mac proxy rejects it with 403.
    if (this.proxySessions.size === 1) return [...this.proxySessions.keys()][0];
    return undefined;
  }

  /** Forwards git smart-HTTP or GitHub API straight to PlatformEdge (`GitHubEgress` + `GitHubApiEgress`), zero GitHub tokens on VM. */
  private async forwardToPlatformEdge(targetUrl: string, req: Request, authHeader?: string): Promise<Response> {
    const headers = new Headers();
    req.headers.forEach((v, k) => {
      const lk = k.toLowerCase();
      if (lk === "host" || lk === "authorization" || lk === "cookie" || lk === "connection" || lk === "content-length") return;
      headers.set(k, v);
    });
    if (authHeader) headers.set("authorization", authHeader);
    try {
      const body = req.method !== "GET" && req.method !== "HEAD" ? await req.arrayBuffer() : undefined;
      const res = await fetch(targetUrl, { method: req.method, headers, body, redirect: "manual" });
      if (res.status >= 300 && res.status < 400) {
        return new Response("upstream redirect blocked", { status: 403 });
      }
      const resBody = await res.arrayBuffer();
      // A 401 with auth.unauthenticated means this pre-existing VM lacks a PlatformEdge TLS rule
      // (upstream GitHub 401s are mapped to 403 by GitHubEgress/GitHubApiEgress); disable edge so
      // subsequent operations fall back cleanly to per-request App tokens.
      if (res.status === 401 && new TextDecoder().decode(resBody).includes("auth.unauthenticated")) {
        this.edgeDisabled = true;
        this.syncProxyWiring();
      }
      const outHeaders = new Headers();
      res.headers.forEach((v, k) => {
        if (!STRIP_EDGE_RES_HEADERS.has(k.toLowerCase())) outHeaders.set(k, v);
      });
      return new Response(resBody, { status: res.status, headers: outHeaders });
    } catch (e) {
      return new Response(`PlatformEdge GitHub proxy error: ${(e as Error).message}`, { status: 502 });
    }
  }

  /** Relays a `proxy.request` to the control plane -> Mac bridge and returns the HTTP Response. */
  private async relayViaControlPlane(body: GithubProxyRequest): Promise<Response> {
    const api = this.api;
    if (!api) return new Response("machine agent not ready", { status: 503 });
    const id = body.id;
    let res: GithubProxyResponse;
    try {
      res = await new Promise<GithubProxyResponse>((resolve, reject) => {
        const timer = setTimeout(() => {
          this.pendingProxy.delete(id);
          reject(new Error("GitHub proxy request timed out"));
        }, PROXY_TIMEOUT_MS);
        this.pendingProxy.set(id, { resolve, reject, timer });
        api.send({ op: "ext", ns: GITHUB_NS, type: "proxy.request", id, body });
      });
    } catch (e) {
      return new Response((e as Error).message, { status: 504 });
    }
    const headers = new Headers();
    for (const [k, v] of Object.entries(res.headers ?? {})) {
      if (!STRIP_EDGE_RES_HEADERS.has(k.toLowerCase())) headers.set(k, v);
    }
    if (res.error && !res.bodyBase64) {
      headers.set("content-type", "text/plain; charset=utf-8");
      return new Response(res.error, { status: res.status, headers });
    }
    const payload = res.bodyBase64 ? Buffer.from(res.bodyBase64, "base64") : null;
    return new Response(payload, { status: res.status, headers });
  }

  /** One request from the helper or the gh wrapper. The answer is the script's stdout. */
  private async local(f: URLSearchParams): Promise<string> {
    const op = f.get("op");
    const input = f.get("input") ?? "";
    const sessionId = this.sessionFor(f.get("session") ?? "", f.get("cwd") ?? "");
    if (op === "token") {
      const repo = parseRepoPath(input);
      // Mac reverse proxy mode for this session: route gh through the zero-token loopback proxy.
      if (sessionId && this.proxySessions.has(sessionId)) {
        const ps = this.proxySessions.get(sessionId)!;
        if (!repo || !ps.repo || ps.repo.toLowerCase() === repo.toLowerCase()) {
          return `proxy=${this.ensureLoopbackProxy()}`;
        }
      }
      // Transparent network-boundary egress: gh talks natively to https://api.github.com with
      // the non-secret sentinel token; Freestyle Outbound TLS injects real auth at the boundary.
      if (this.transparentEgressEnabled()) {
        return "transparent=1";
      }
      // PlatformEdge loopback mode: route gh straight through the zero-token loopback proxy!
      if (this.activeEdge()) {
        return `proxy=${this.ensureLoopbackProxy()}`;
      }
      // Control-plane App token mode: fetch a fresh short-lived token per invocation (never stale).
      return (await this.credential(repo, sessionId)).token;
    }
    // Multi-host GHE tokens are never stored or handed out on the VM.
    if (op === "hosts-get" || op === "hosts-erase") return "";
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
    let proxied = false;
    if (attrs.get("protocol") !== gh.protocol || attrs.get("host")?.toLowerCase() !== gh.host) {
      const via = proxies.find((x) => x.protocol === attrs.get("protocol") && x.host === attrs.get("host")?.toLowerCase() && (path ?? "").startsWith(x.prefix));
      if (!via) return "";
      path = path!.slice(via.prefix.length);
      proxied = true;
    }
    const repo = parseRepoPath(path);
    if (op === "erase") {
      this.cache.delete(`${sessionId ?? ""}|${repo ?? ""}`);
      return "";
    }
    if (op !== "get") return "";
    // Under transparent network-boundary egress, never pull a raw GitHub token into the VM:
    // Freestyle Outbound TLS injects auth at the network boundary.
    if (this.transparentEgressEnabled()) return "";
    let c: GithubTokenResult;
    try {
      c = await this.credential(repo, sessionId);
    } catch (e) {
      // NEVER fall back to handing out a personal token when the control plane refuses the repo!
      if (proxied) return "";
      throw e;
    }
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
        else w.reject(new TokenRefused(b.error ?? "no token", b.code, b.detail));
        return;
      }
      case "proxy.response": {
        const b = (msg.body ?? {}) as Partial<GithubProxyResponse>;
        const id = (typeof b.id === "string" && b.id) || msg.id;
        const w = id ? this.pendingProxy.get(id) : undefined;
        if (!w) return;
        this.pendingProxy.delete(id!);
        clearTimeout(w.timer);
        w.resolve({
          id: id!,
          status: typeof b.status === "number" ? b.status : 502,
          headers: b.headers && typeof b.headers === "object" ? b.headers : {},
          ...(typeof b.bodyBase64 === "string" ? { bodyBase64: b.bodyBase64 } : {}),
          ...(typeof b.error === "string" ? { error: b.error } : {}),
        });
        return;
      }
      case "proxy.session": {
        const b = (msg.body ?? {}) as Partial<GithubProxySession>;
        if (typeof b.sessionId === "string" && b.sessionId) {
          if (b.enabled) {
            this.proxySessions.set(b.sessionId, {
              repo: parseRepoPath(b.repo),
              user: typeof b.user === "string" ? b.user : "",
              host: typeof b.host === "string" && b.host ? b.host : "github.com",
            });
          } else {
            this.proxySessions.delete(b.sessionId);
          }
          this.syncProxyWiring();
        }
        if (msg.id) api.reply(msg, { proxyUrl: activeLoopbackProxyOrigin });
        return;
      }
      case "forget": {
        const b = (msg.body ?? {}) as GithubForget;
        for (const k of [...this.cache.keys()]) {
          const [s, r] = k.split("|");
          if ((b.sessionId === undefined || s === b.sessionId) && (b.repo === undefined || r === b.repo)) this.cache.delete(k);
        }
        if (b.sessionId !== undefined && !b.keepAccounts && b.repo === undefined) {
          this.proxySessions.delete(b.sessionId);
          this.syncProxyWiring();
          this.cleanLegacySyncedGh();
        }
        return;
      }
      case "accounts": {
        // Never write raw personal tokens to ~/.config/gh/hosts.yml on the VM.
        this.cleanLegacySyncedGh();
        wireGitProxies(api.home);
        return;
      }
      case "identity": {
        applyGitIdentity(api.home, cleanGitIdentity(msg.body));
        return;
      }
      case "seal": {
        // Before a snapshot: drop all cached tokens, clear proxy state, and ensure zero tokens on disk.
        this.cache.clear();
        this.proxySessions.clear();
        this.syncProxyWiring();
        this.cleanLegacySyncedGh();
        return api.reply(msg, {});
      }
      case "status": {
        const p = this.paths ?? githubPaths(api.home);
        wireGitProxies(api.home);
        const accounts: GithubAccountInfo[] = [...this.proxySessions.values()].map((ps) => ({
          host: ps.host,
          user: ps.user,
          active: true,
        }));
        const body: GithubMachineStatus = {
          installed: !!this.server,
          binDir: p.binDir,
          sock: p.sock,
          cached: this.cache.size,
          ghConfigDir: p.ghConfigDir,
          accounts,
          proxyUrl: activeLoopbackProxyOrigin,
        };
        return api.reply(msg, body);
      }
      default:
        if (msg.id) api.reply(msg, { error: `unknown github message ${msg.type}` });
    }
  }

  shutdown() {
    if (this.rewire) clearInterval(this.rewire);
    void this.server?.stop(true);
    void this.proxyServer?.stop(true);
    activeLoopbackProxyOrigin = null;
    activeLoopbackProxyRepos = null;
    if (this.paths) rmSync(this.paths.sock, { force: true });
    for (const w of this.pending.values()) clearTimeout(w.timer);
    for (const w of this.pendingProxy.values()) clearTimeout(w.timer);
  }
}

const githubExt = new GithubExt();
export const github: MachineExt = githubExt;
export const syncGithubEnv = () => githubExt.syncEnv();
