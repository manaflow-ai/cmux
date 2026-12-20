#!/usr/bin/env bun
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { CloudClient, resolveWorkspaceTerminalTarget } from "@cloud-ts/client";
import type { FromControl, ThreadInfo } from "@cloud-ts/protocol";
import { accountAuth } from "./auth.ts";
import { CloudV3Bridge } from "./cloud-v3.ts";
import { serveShared } from "./browser-shared.ts";
import { type Dial, egressAsk, streamDial } from "./browser.ts";
import { DEFAULT_URL, HARNESS_ID, backendEnv, cmuxBeside, optionsFromEnv } from "./config.ts";
import { SessionStore } from "./state.ts";
import { type TermIo, type TermRun, runTerm, termStatus, termWipes } from "./term.ts";

// Turns Cloud v2 on and off for cmux, and opens a Cloud v2 machine's terminal.
//
//   cmux-cloud-v2 enable [--url URL] [--token T | --token-keychain] [--agent claude] [--size sm]
//                        [--models a,b] [--dir HARNESS_DIR] [--state DIR] [--debug LOG]
//   cmux-cloud-v2 disable [--dir HARNESS_DIR]
//   cmux-cloud-v2 status [--dir HARNESS_DIR]
//   cmux-cloud-v2 term (--machine ID | --thread ID | --session CMUX_CHAT_ID)
//
// "On" is one harness profile, `cloud-v2.toml`, in cmux's harness folder: cmux's agent daemon
// watches that folder, so the switch takes effect with no restart. The profile starts the
// bridge (main.ts) and carries its settings as environment.

const MAIN = resolve(import.meta.dir, "main.ts");

/** The folder cmux reads a person's harness profiles from (cmux-tui acpmux `ProfileSources`). */
export function harnessDir(env: Record<string, string | undefined> = process.env): string {
  const base = env.XDG_CONFIG_HOME || join(homedir(), ".config");
  return join(base, process.platform === "darwin" ? "cmux-next" : "cmux", "harnesses");
}

export type EnableOptions = {
  url?: string;
  token?: string;
  tokenKeychain?: boolean;
  agent?: string;
  size?: string;
  models?: string;
  state?: string;
  debug?: string;
  /** More environment for the bridge, by variable name (CMUX_CLOUD_V2_GITHUB_LOGIN, CMUX_CLOUD_V2_HARNESS_HOME, ...). */
  env?: Record<string, string>;
  /** The program that runs main.ts; default: this Bun. */
  bun?: string;
};

const q = (s: string) => JSON.stringify(s);

/** The profile file's text. */
export function profileToml(o: EnableOptions = {}): string {
  const env: [string, string][] = [
    ["CMUX_CLOUD_V2_URL", q((o.url ?? DEFAULT_URL).replace(/\/+$/, ""))],
    ["BUN_OPTIONS", q("")],
  ];
  if (o.tokenKeychain) env.push(["CMUX_CLOUD_V2_TOKEN", `{ keychain = ${q(`cmux-harness/${HARNESS_ID}/CMUX_CLOUD_V2_TOKEN`)} }`]);
  else if (o.token) env.push(["CMUX_CLOUD_V2_TOKEN", q(o.token)]);
  if (o.agent) env.push(["CMUX_CLOUD_V2_AGENT", q(o.agent)]);
  if (o.size) env.push(["CMUX_CLOUD_V2_SIZE", q(o.size)]);
  if (o.models) env.push(["CMUX_CLOUD_V2_MODELS", q(o.models)]);
  if (o.state) env.push(["CMUX_CLOUD_V2_STATE", q(resolve(o.state))]);
  if (o.debug) env.push(["CMUX_CLOUD_V2_DEBUG", q(resolve(o.debug))]);
  for (const [k, v] of Object.entries(o.env ?? {})) env.push([k, q(v)]);
  return [
    "# cmux Cloud v2 (experimental). Written by `cmux-cloud-v2 enable`; `cmux-cloud-v2 disable` removes it.",
    "schema = 1",
    `id = ${q(HARNESS_ID)}`,
    `name = "Cloud v2"`,
    `description = "Chats on cmux Cloud v2 (experimental)"`,
    `icon = "sf:cloud"`,
    `protocol = "acp"`,
    `command = ${q(o.bun ?? process.execPath)}`,
    `args = [${q(MAIN)}]`,
    `family = ${q(HARNESS_ID)}`,
    "",
    "[env]",
    ...env.map(([k, v]) => `${k} = ${v}`),
    "",
    "[capabilities]",
    `effort = ["low", "medium", "high", "xhigh", "max"]`,
    "permission_modes = true",
    "resume = true",
    "",
  ].join("\n");
}

function flags(argv: string[]): Record<string, string | true> {
  const out: Record<string, string | true> = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!;
    if (!a.startsWith("--")) continue;
    const next = argv[i + 1];
    if (next === undefined || next.startsWith("--")) out[a.slice(2)] = true;
    else {
      out[a.slice(2)] = next;
      i++;
    }
  }
  return out;
}

/**
 * `browser-proxy --file STATE`: the Cloud browser's proxy for this computer's bridges (browser-shared.ts). A bridge
 * starts it; it signs in as the bridge does and ends by itself.
 */
async function browserProxy(f: Record<string, string | true>) {
  if (typeof f.file !== "string") throw new Error("browser-proxy is started by the bridge: --file STATE");
  const o = optionsFromEnv(process.env);
  const opts: { baseUrl: string; token?: string; team?: string; space?: string; fetch?: typeof fetch } = { baseUrl: o.baseUrl, token: o.token, team: o.team, space: o.space };
  const auth = accountAuth(opts, o.tokenCommand);
  const dial = streamDial(opts);
  const client = new CloudClient(opts);
  const signedDial: Dial = async (machineId, port, host) => {
    // The socket reads the token as it is: the first call of an account signed in by command mints it.
    if (auth.byCommand && !opts.token) await opts.fetch!(`${o.baseUrl}/v1/health`).catch(() => undefined);
    return dial(machineId, port, host);
  };
  const served = await serveShared(f.file, signedDial, { exit: (code) => process.exit(code), egress: egressAsk(() => client.call("GET", "/v1/capabilities"), signedDial) });
  if (served === "served-by-another") process.exit(0);
}

export { TERM_WIPE, termWipes } from "./term.ts";

export type ResolvedBridgeTermTarget =
  | { kind: "machine"; machineId: string; threadId?: string }
  | { kind: "workspace"; workspaceId: string; threadId?: string };

/**
 * Resolves the target for `cmux-cloud-v2 term`: legacy machine-bound threads keep using `machineId`,
 * while workspace-bound threads (`thread.runtime?.kind === "workspace"`, where `thread.machineId` is null)
 * or `--workspace <id>` resolve through `@cloud-ts/client` `resolveWorkspaceTerminalTarget`.
 */
export function resolveBridgeTermTarget(input: {
  machineId?: string;
  workspaceId?: string;
  thread?: Pick<ThreadInfo, "id" | "machineId" | "runtime">;
  workspaceRuntimeEnabled?: boolean;
}): ResolvedBridgeTermTarget {
  const threadId = input.thread?.id;
  const threadWorkspaceId = input.thread?.runtime?.kind === "workspace" ? input.thread.runtime.workspaceId : undefined;
  const workspaceEnabled = input.workspaceRuntimeEnabled === true || Boolean(threadWorkspaceId);

  if (workspaceEnabled && (threadWorkspaceId || input.workspaceId)) {
    const resolved = resolveWorkspaceTerminalTarget({
      cloudWorkspaceV3Enabled: true,
      workspaceTarget: threadWorkspaceId ? { kind: "cloud", workspaceId: threadWorkspaceId } : undefined,
      explicitOverride: input.workspaceId ? { kind: "cloud", workspaceId: input.workspaceId } : undefined,
    });
    if (resolved.kind === "cloud") {
      return { kind: "workspace", workspaceId: resolved.workspaceId, ...(threadId ? { threadId } : {}) };
    }
  }

  const machineId = input.machineId ?? input.thread?.machineId ?? undefined;
  if (machineId) {
    return { kind: "machine", machineId, ...(threadId ? { threadId } : {}) };
  }
  throw new Error("name a machine or workspace: --machine ID, --workspace ID, --thread ID or --session CMUX_CHAT_ID (a chat that has started)");
}

async function term(f: Record<string, string | true>) {
  const tty = process.stdout.isTTY === true;
  const size = () => ({ cols: process.stdout.columns || 120, rows: process.stdout.rows || 30 });
  const exit = (code: number) => {
    if (process.stdin.isTTY) process.stdin.setRawMode(false);
    process.exit(code);
  };
  const io: TermIo = { tty, out: (d) => void process.stdout.write(d), err: (l) => void process.stderr.write(`${l}\n`), size, exit };
  // Raw from the start: a key typed while the machine wakes is kept for its shell, not echoed here.
  if (process.stdin.isTTY) process.stdin.setRawMode(true);
  const started = Date.now();
  let run: TermRun | undefined;
  // What went wrong before there is a terminal (no sign-in, no such chat, no network) stays on the screen as well:
  // a tab that runs only this program closes with it.
  const refuse = (message: string) => {
    if (!tty) {
      process.stderr.write(`Cloud terminal: ${message}\n`);
      return exit(1);
    }
    process.stdout.write(`\r\x1b[2KCloud terminal: ${message}\r\n\x1b[2mPress any key to close.\x1b[0m`);
    process.stdin.on("data", () => exit(1));
  };
  const o = optionsFromEnv({ ...process.env, ...(typeof f.url === "string" ? { CMUX_CLOUD_V2_URL: f.url } : {}) });
  const opts = { baseUrl: o.baseUrl, token: o.token, team: o.team, space: o.space };
  accountAuth(opts, o.tokenCommand);
  const client = new CloudClient(opts);
  let machineId = typeof f.machine === "string" ? f.machine : undefined;
  const workspaceFlag = typeof f.workspace === "string" ? f.workspace : undefined;
  let threadId = typeof f.thread === "string" ? f.thread : undefined;
  const cloudV3 = new CloudV3Bridge(client);
  // The first second shows nothing; a lookup that takes longer says it connects.
  let shown: string | undefined;
  const early = setInterval(() => {
    const line = run ? undefined : termStatus(undefined, Date.now() - started);
    if (line && tty) process.stdout.write(`\r\x1b[2K\x1b[2m${(shown = line)}\x1b[0m`);
  }, 500);
  let target: ResolvedBridgeTermTarget;
  try {
    if (typeof f.session === "string") threadId = new SessionStore(o.statePath).get(f.session)?.threadId;
    const thread = !machineId && threadId ? await client.thread(threadId) : undefined;
    const workspaceRuntimeEnabled = workspaceFlag || thread?.runtime?.kind === "workspace" ? await cloudV3.workspaceEnabled() : false;
    target = resolveBridgeTermTarget({ machineId, workspaceId: workspaceFlag, thread, workspaceRuntimeEnabled });
  } catch (e) {
    clearInterval(early);
    return refuse((e as Error).message);
  }
  clearInterval(early);
  if (target.kind === "workspace") {
    try {
      const command = typeof f.run === "string" && f.run.trim() ? f.run : "pwd";
      const res = await cloudV3.execHome({ workspaceId: target.workspaceId, threadId: target.threadId, command });
      if (res.stdout) io.out(res.stdout);
      if (res.stderr) io.err(res.stderr);
      return exit(res.exitCode ?? (res.ok ? 0 : 1));
    } catch (e) {
      return refuse((e as Error).message);
    }
  }
  machineId = target.machineId;
  let termId = "";
  const newTermId = () => (termId = `t_${crypto.randomUUID().slice(0, 12)}`);
  const live = client.live(
    (m: FromControl) => run?.message(m),
    (s) => run?.socket(s),
  );
  // `--clear`: a host that types this command into a shell (twice, when the shell was still starting) has it
  // on the screen; wipe the screen and its scrollback just before the machine's first bytes, on a real terminal.
  // `--run COMMAND`: typed for the person once the shell answers; the shell stays for more.
  // The line drawn while the chat was looked up is handed on: the shell's first bytes erase it.
  run = runTerm({ io, send: (m) => live.send(m), machineId, newTermId, threadId, wipe: termWipes(f, tty), run: typeof f.run === "string" && f.run.trim() ? f.run : undefined, shown });
  const ticking = run;
  // Whether the machine sleeps, to say that it wakes at once. Asked beside the open, never before it: only a hint.
  void client
    .machines()
    .then((all) => ticking.machine(all.find((m) => m.id === machineId)?.state))
    .catch(() => undefined);
  if (process.env.CMUX_CLOUD_V2_TIMING === "1") process.stderr.write(`term: open sent ${Date.now() - started} ms\n`);
  setInterval(() => ticking.tick(Date.now() - started), 500);
  // A pane on its way into a split changes size several times in a moment: only the size it settles at is sent,
  // so the shell redraws once.
  let resized: ReturnType<typeof setTimeout> | undefined;
  process.stdout.on("resize", () => {
    clearTimeout(resized);
    resized = setTimeout(() => ticking.resize(), 80);
  });
  process.stdin.on("data", (d: Buffer) => ticking.input(d));
  // Piped input ended: the shell may still be printing, so its own exit ends this, within a bound.
  process.stdin.on("end", () => {
    setTimeout(() => {
      live.send({ op: "term.close", termId });
      exit(0);
    }, 5000);
  });
  // A closed tab hangs this program up: the shell on the machine is told before it goes, not only by the socket.
  for (const sig of ["SIGHUP", "SIGTERM"] as const)
    process.on(sig, () => {
      live.send({ op: "term.close", termId });
      setTimeout(() => exit(0), 150);
    });
}

export async function main(argv: string[]) {
  const [cmd, ...rest] = argv;
  const f = flags(rest);
  // A verb that talks to Cloud, in a build whose environment names no backend: the one its account is on
  // (config.ts `backendEnv`). Started by hand there is no token command either: `cmux` beside this program signs in.
  if (cmd && !["enable", "disable", "status"].includes(cmd) && typeof f.url !== "string") {
    const url = (await backendEnv(process.env, { command: cmuxBeside() })).CMUX_CLOUD_V2_URL;
    if (url) process.env.CMUX_CLOUD_V2_URL = url;
  }
  const dir = typeof f.dir === "string" ? resolve(f.dir) : harnessDir();
  const file = join(dir, `${HARNESS_ID}.toml`);
  const str = (k: string) => (typeof f[k] === "string" ? (f[k] as string) : undefined);
  switch (cmd) {
    case "enable": {
      mkdirSync(dir, { recursive: true });
      writeFileSync(
        file,
        profileToml({
          url: str("url") ?? process.env.CMUX_CLOUD_V2_URL,
          token: str("token") ?? process.env.CMUX_CLOUD_V2_TOKEN,
          tokenKeychain: f["token-keychain"] === true,
          agent: str("agent"),
          size: str("size"),
          models: str("models"),
          state: str("state"),
          debug: str("debug"),
          bun: str("bun"),
        }),
      );
      chmodSync(file, 0o600);
      console.log(`Cloud v2 is on: ${file}`);
      if (f["token-keychain"] === true) console.log(`Store the token: cmux harness secret set ${HARNESS_ID} CMUX_CLOUD_V2_TOKEN`);
      return;
    }
    case "disable":
      rmSync(file, { force: true });
      console.log(`Cloud v2 is off: ${file} removed`);
      return;
    case "status": {
      if (!existsSync(file)) return console.log("Cloud v2 is off");
      const url = /CMUX_CLOUD_V2_URL = "([^"]+)"/.exec(readFileSync(file, "utf8"))?.[1] ?? DEFAULT_URL;
      const ok = await fetch(`${url}/v1/health`).then(
        (r) => r.ok,
        () => false,
      );
      return console.log(`Cloud v2 is on: ${file}\ncontrol plane ${url}: ${ok ? "reachable" : "not reachable"}`);
    }
    case "term":
      return term(f);
    case "browser-proxy":
      return browserProxy(f);
    // Cloud v2 for an agent or a script: start a chat, talk to it, run a command on its machine (cli-cloud.ts).
    case "cloud":
      process.exit(await (await import("./cli-cloud.ts")).cloudCommand(rest));
    // The same operations as MCP tools on stdio.
    case "mcp":
      await (await import("./cli-cloud.ts")).serveMcp(rest);
      process.exit(0);
    // Move to Cloud, Bring Back, AutoCloud and the GitHub card's calls (cli-moves.ts).
    case "move":
    case "presence":
    case "auto":
    case "github":
      for (const word of rest) if (!word.startsWith("--") && ["status", "connect", "carry", "forget"].includes(word)) f[word] = true;
      process.exit(await (await import("./cli-moves.ts")).moveCommand(cmd, f));
    default:
      console.log("usage: cmux-cloud-v2 enable|disable|status|term|cloud|mcp  (see apps/cmux-bridge/src/cli.ts; `cloud help` lists the Cloud commands)");
      process.exitCode = cmd ? 2 : 0;
  }
}

if (import.meta.main) await main(process.argv.slice(2));
