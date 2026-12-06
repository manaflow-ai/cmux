#!/usr/bin/env bun
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { CloudClient } from "@cloud-ts/client";
import type { FromControl } from "@cloud-ts/protocol";
import { accountAuth } from "./auth.ts";
import { serveShared } from "./browser-shared.ts";
import { type Dial, egressAsk, streamDial } from "./browser.ts";
import { DEFAULT_URL, HARNESS_ID, backendEnv, cmuxBeside, optionsFromEnv } from "./config.ts";
import { SessionStore } from "./state.ts";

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

/** Cursor home, erase the screen, erase the scrollback. */
export const TERM_WIPE = "\x1b[H\x1b[2J\x1b[3J";

/** Whether `term` wipes the screen before the machine's first output: asked for, and on a terminal. */
export function termWipes(f: Record<string, string | true>, tty: boolean): boolean {
  return f.clear === true && tty;
}

async function term(f: Record<string, string | true>) {
  const o = optionsFromEnv({ ...process.env, ...(typeof f.url === "string" ? { CMUX_CLOUD_V2_URL: f.url } : {}) });
  const opts = { baseUrl: o.baseUrl, token: o.token, team: o.team, space: o.space };
  accountAuth(opts, o.tokenCommand);
  const client = new CloudClient(opts);
  let machineId = typeof f.machine === "string" ? f.machine : undefined;
  let threadId = typeof f.thread === "string" ? f.thread : undefined;
  if (typeof f.session === "string") threadId = new SessionStore(o.statePath).get(f.session)?.threadId;
  if (!machineId && threadId) machineId = (await client.thread(threadId)).machineId ?? undefined;
  if (!machineId) throw new Error("name a machine: --machine ID, --thread ID or --session CMUX_CHAT_ID (a chat that has started)");
  const termId = `t_${crypto.randomUUID().slice(0, 12)}`;
  const size = () => ({ cols: process.stdout.columns || 120, rows: process.stdout.rows || 30 });
  const done = (code: number) => {
    if (process.stdin.isTTY) process.stdin.setRawMode(false);
    process.exit(code);
  };
  // `--clear`: the tab a chat opens was typed this command (twice, when the local shell was still
  // starting), and the local `clear` before it depends on that shell's TERM. Wipe the screen and its
  // scrollback just before the machine's first bytes, and only on a real terminal.
  let wipe = termWipes(f, process.stdout.isTTY === true);
  const live = client.live((m: FromControl) => {
    if (m.op === "term.data" && m.termId === termId) {
      if (wipe) process.stdout.write(TERM_WIPE);
      wipe = false;
      process.stdout.write(Buffer.from(m.data, "base64"));
    }
    if (m.op === "term.exit" && m.termId === termId) done(m.code ?? 0);
    else if (m.op === "error") {
      process.stderr.write(`${m.message}\n`);
      done(1);
    }
  });
  // The chat is named with it: its terminal opens where its agent works on the machine, not at home.
  live.send({ op: "term.open", machineId, termId, ...size(), ...(threadId ? { threadId } : {}) });
  if (process.stdin.isTTY) process.stdin.setRawMode(true);
  process.stdout.on("resize", () => live.send({ op: "term.resize", termId, ...size() }));
  process.stdin.on("data", (d: Buffer) => live.send({ op: "term.input", termId, data: d.toString("base64") }));
  // Piped input ended: the shell may still be printing, so its own exit ends this, within a bound.
  process.stdin.on("end", () => {
    setTimeout(() => {
      live.send({ op: "term.close", termId });
      done(0);
    }, 5000);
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
