import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import type { AgentKind, MachineSize } from "@cloud-ts/protocol";
import { type RunTokenCommand, parseMinted, runCommand, tokenCommand } from "./auth.ts";
import type { BridgeOptions } from "./bridge.ts";
import { sharedProxyFile, startShared, type ProxyOwner, ownerFromEnv } from "./browser-shared.ts";
import { credentialsCommand } from "./model-login.ts";

/** The harness id cmux knows the bridge by. The composer page looks for exactly this id. */
export const HARNESS_ID = "cloud-v2";

/**
 * Where Cloud is mounted on the API a cmux account signs in to: `<api origin>/v1/cloud/v2`, then the control
 * plane's own `/v1/...` routes. It is the same in every environment, so no build carries a Cloud address of its own:
 * the sign-in names the API (`backendEnv`) and Cloud is there.
 */
export const CLOUD_MOUNT = "/v1/cloud/v2";

/** A control plane run on this computer (`bun run dev` in cloud-ts): where a build with no sign-in to ask looks. */
export const LOCAL_URL = "http://127.0.0.1:4780";

/** The local control plane: what `cmux-cloud-v2 enable` writes with no --url. */
export const DEFAULT_URL = LOCAL_URL;

/**
 * The control plane this bridge talks to: CMUX_CLOUD_V2_URL, which `backendEnv` sets from the account's sign-in and a
 * person may set outright (a control plane on this computer). With neither, the local one.
 */
export function controlPlaneUrl(env: Record<string, string | undefined> = process.env): string {
  return (env.CMUX_CLOUD_V2_URL?.trim() || LOCAL_URL).replace(/\/+$/, "");
}

/**
 * Cloud on the API an account token is for: `<api origin>/v1/cloud/v2`. Only an https origin, or http on this
 * computer (a local backend), and nothing with a path, query or login of its own.
 */
export function cloudOf(apiOrigin: string | undefined): string | undefined {
  let u: URL;
  try {
    u = new URL(apiOrigin?.trim() ?? "");
  } catch {
    return undefined;
  }
  const local = u.hostname === "127.0.0.1" || u.hostname === "localhost" || u.hostname === "[::1]";
  if (u.protocol !== "https:" && !(u.protocol === "http:" && local)) return undefined;
  if (u.username || u.password || u.search || u.hash || (u.pathname !== "/" && u.pathname !== "")) return undefined;
  return `${u.origin}${CLOUD_MOUNT}`;
}

/** How long the API origin a token command named is kept (`backendEnv`): a bridge starts with every chat. */
const ORIGIN_LIFE_MS = 600_000;

/**
 * `env` with the control plane named for a build whose environment names none.
 *
 * What reaches the bridge of any build is how it signs in: the app's own token command, whose answer names the API
 * the account is on (`api_origin`). Cloud is mounted on that API (`cloudOf`), and a token for one deployment is good
 * nowhere else, so that is the backend: production's for a production account, development's for a development
 * one. A tagged dev build sends its build space with every call, and production refuses a build space, so a build
 * under test cannot read or change real Cloud data. Asked once per ten minutes per command (kept in
 * `<state>/backend.json`: an origin, never a token).
 *
 * Unchanged: a URL named outright (CMUX_CLOUD_V2_URL), a fixed token, and a signed-out cmux.
 */
export async function backendEnv(
  env: Record<string, string | undefined> = process.env,
  deps: { run?: RunTokenCommand; now?: () => number; command?: string[] } = {},
): Promise<Record<string, string | undefined>> {
  if (env.CMUX_CLOUD_V2_URL?.trim() || env.CMUX_CLOUD_V2_TOKEN) return env;
  const command = tokenCommand(env.CMUX_CLOUD_V2_TOKEN_COMMAND) ?? deps.command;
  if (!command) return env;
  const now = (deps.now ?? Date.now)();
  const file = join(env.CMUX_CLOUD_V2_STATE || join(homedir(), ".cmux", "cloud-v2"), "backend.json");
  const key = JSON.stringify(command);
  let kept: Record<string, { apiOrigin?: unknown; at?: unknown }> = {};
  try {
    kept = JSON.parse(readFileSync(file, "utf8")) as typeof kept;
  } catch {
    // Not asked yet.
  }
  const had = kept[key];
  let apiOrigin = typeof had?.apiOrigin === "string" && typeof had.at === "number" && now - had.at < ORIGIN_LIFE_MS && now >= had.at ? had.apiOrigin : undefined;
  if (!apiOrigin) {
    apiOrigin = parseMinted(await (deps.run ?? runCommand)(command))?.apiOrigin;
    if (!apiOrigin) return env;
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
      writeFileSync(file, JSON.stringify({ ...kept, [key]: { apiOrigin, at: now } }), { mode: 0o600 });
    } catch {
      // Asked again next time.
    }
  }
  const url = cloudOf(apiOrigin);
  return url ? { ...env, CMUX_CLOUD_V2_URL: url } : env;
}

/**
 * `cmux` beside this program (an app bundle keeps both in one folder): how a program started by hand signs in.
 * CMUX_CLI names it outright: the app downloads this program on first use into a cache folder that has no
 * `cmux` (cmux-tui-core tool_packs.rs sets it to the app's bin/cmux).
 */
export function cmuxBeside(exe = process.execPath, env: Record<string, string | undefined> = process.env): string[] | undefined {
  const beside = env.CMUX_CLI || join(dirname(exe), "cmux");
  return existsSync(beside) ? [beside, "--json", "auth", "token"] : undefined;
}

/**
 * The bridge's settings, from the environment the harness profile gives it:
 * CMUX_CLOUD_V2_URL (the control plane; default `controlPlaneUrl`), CMUX_CLOUD_V2_TOKEN (its bearer token: an API token
 * or the cmux account's JWT), CMUX_CLOUD_V2_TOKEN_COMMAND (with no token: a JSON argv that prints
 * the cmux account's token, `["cmux","--json","auth","token"]`; auth.ts), CMUX_CLOUD_V2_TEAM (the team to act in; default the token's own),
 * CMUX_CLOUD_V2_AGENT (claude), CMUX_CLOUD_V2_SIZE (sm), CMUX_CLOUD_V2_MODELS (a,b,c),
 * CMUX_CLOUD_V2_STATE (~/.cmux/cloud-v2), CMUX_CLOUD_V2_DEBUG (a log file path).
 */
export function optionsFromEnv(env: Record<string, string | undefined> = process.env): BridgeOptions {
  const stateDir = env.CMUX_CLOUD_V2_STATE || join(homedir(), ".cmux", "cloud-v2");
  return {
    baseUrl: controlPlaneUrl(env),
    token: env.CMUX_CLOUD_V2_TOKEN || undefined,
    team: env.CMUX_CLOUD_V2_TEAM || undefined,
    space: buildSpace(env),
    tokenCommand: tokenCommand(env.CMUX_CLOUD_V2_TOKEN_COMMAND),
    credentialsCommand: credentialsCommand(env.CMUX_CLOUD_V2_CREDENTIALS_COMMAND),
    terminalCommand: terminalCommand(env) ?? terminalLauncher(env, stateDir),
    terminalArgv: terminalArgv(env, stateDir),
    agent: (env.CMUX_CLOUD_V2_AGENT || "claude") as AgentKind,
    size: (env.CMUX_CLOUD_V2_SIZE || "sm") as MachineSize,
    statePath: join(stateDir, "sessions.json"),
    models: (env.CMUX_CLOUD_V2_MODELS || "").split(",").filter(Boolean),
    // How long opening a chat waits for Cloud, in ms (bridge.ts `loadWaitMs`; default 20 s).
    ...(Number(env.CMUX_CLOUD_V2_LOAD_WAIT_MS) > 0 ? { loadWaitMs: Number(env.CMUX_CLOUD_V2_LOAD_WAIT_MS) } : {}),
  };
}

/**
 * The Cloud browser's shared proxy for a bridge started with `env` (browser-shared.ts): one per backend, space and
 * team, started as this program's `browser-proxy` with the bridge's own settings and the backend it resolved.
 * None with CMUX_CLOUD_V2_BROWSER_PROXY=own: the bridge runs its own, which ends with it.
 */
export function sharedBrowserFromEnv(env: Record<string, string | undefined> = process.env, self = selfCommand()): { file: string; start: (file: string) => void; owner: ProxyOwner } | undefined {
  if (env.CMUX_CLOUD_V2_BROWSER_PROXY === "own") return undefined;
  const baseUrl = controlPlaneUrl(env);
  const stateDir = env.CMUX_CLOUD_V2_STATE || join(homedir(), ".cmux", "cloud-v2");
  return {
    file: sharedProxyFile(stateDir, { baseUrl, space: buildSpace(env), team: env.CMUX_CLOUD_V2_TEAM || undefined }),
    start: (file) => startShared(self, file, { ...env, CMUX_CLOUD_V2_URL: baseUrl, BUN_OPTIONS: "" }),
    // The daemon, not the agent host this bridge runs under: the proxy outlives the idle chat.
    owner: ownerFromEnv(env),
  };
}

/**
 * A tagged dev build's data space, from the variable the app sets for every child it starts
 * (CMUX_BUILD_SPACE, `dev:<slug>`; cmux-tui/crates/cmux-build-space). Nightly and stable set none.
 * A value that is not a space is refused: the bridge does not start, so a dev build never falls
 * back to nightly's data.
 */
export function buildSpace(env: Record<string, string | undefined>): string | undefined {
  const value = env.CMUX_BUILD_SPACE ?? env.CMUX_MOBILE_BUILD_SPACE;
  if (value === undefined) return undefined;
  if (!/^dev:[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$/.test(value)) throw new Error("CMUX_BUILD_SPACE is not a build space (dev:<slug>): Cloud v2 does not start");
  return value;
}

const sh = (s: string) => `'${s.replaceAll("'", "'\\''")}'`;

/**
 * This program as a shell command that takes the CLI's verbs (`term`, `move`, ...; cli.ts). Compiled
 * into one executable (`bun build --compile`), that executable is the bridge and the CLI both
 * (main.ts hands a verb to cli.ts); from source it is Bun running cli.ts.
 */
export function selfCommand(bun = process.execPath, compiled = COMPILED): string {
  return compiled ? sh(bun) : `${sh(bun)} ${sh(join(import.meta.dir, "cli.ts"))}`;
}

/** Whether this runs from a compiled executable: Bun serves its sources from its own file system then. */
const COMPILED = import.meta.dir.startsWith("/$bunfs") || /^[A-Za-z]:[\\/]~BUN/.test(import.meta.dir);

/**
 * The shell command that opens a machine's terminal (cli.ts `term`), less the thread it names:
 * what the chat's terminal button runs in a cmux terminal tab. It carries where the control plane
 * is and how to sign in by command, never a token: a bridge given a fixed token has none here
 * unless CMUX_CLOUD_V2_TERM_COMMAND names one (`terminalLauncher` is its way). `--clear` has the
 * terminal wipe the tab first, so the machine's shell does not start under this command line.
 */
export function terminalCommand(env: Record<string, string | undefined>, bun = process.execPath, compiled = COMPILED): string | undefined {
  if (env.CMUX_CLOUD_V2_TERM_COMMAND) return env.CMUX_CLOUD_V2_TERM_COMMAND;
  if (env.CMUX_CLOUD_V2_TOKEN) return undefined;
  // The control plane this bridge resolved (`controlPlaneUrl`), named outright: the terminal tab's
  // own environment must not pick another one.
  const named: Record<string, string | undefined> = { ...env, CMUX_CLOUD_V2_URL: controlPlaneUrl(env) };
  const vars = ["CMUX_CLOUD_V2_URL", "CMUX_CLOUD_V2_TOKEN_COMMAND", "CMUX_CLOUD_V2_TEAM", "CMUX_BUILD_SPACE"].flatMap((k) => (named[k] ? [`${k}=${sh(named[k]!)}`] : []));
  return ["env", ...vars, "BUN_OPTIONS=", selfCommand(bun, compiled), "term", "--clear"].join(" ");
}

/**
 * The same terminal as a program and its arguments, less the thread it names: what a host that can start a tab on a
 * program runs as the tab's own program, with no shell before it. Nothing is typed, so nothing is echoed, no shell
 * names the tab after the command, and no leftover of a typed line reaches the machine's shell. `/usr/bin/env` sets
 * the settings (the tab's environment stays the host's own), and there is no `--clear`: the screen starts empty.
 * A bridge given a fixed token runs its launcher file; one given a command of its own (CMUX_CLOUD_V2_TERM_COMMAND,
 * a shell line) has no such form.
 */
export function terminalArgv(env: Record<string, string | undefined>, stateDir: string, bun = process.execPath, compiled = COMPILED): string[] | undefined {
  if (env.CMUX_CLOUD_V2_TERM_COMMAND) return undefined;
  const self = compiled ? [bun] : [bun, join(import.meta.dir, "cli.ts")];
  if (env.CMUX_CLOUD_V2_TOKEN) return terminalLauncher(env, stateDir, self.map(sh).join(" ")) ? [join(stateDir, "term")] : undefined;
  const named: Record<string, string | undefined> = { ...env, CMUX_CLOUD_V2_URL: controlPlaneUrl(env) };
  const vars = ["CMUX_CLOUD_V2_URL", "CMUX_CLOUD_V2_TOKEN_COMMAND", "CMUX_CLOUD_V2_TEAM", "CMUX_BUILD_SPACE"].flatMap((k) => (named[k] ? [`${k}=${named[k]}`] : []));
  return ["/usr/bin/env", ...vars, "BUN_OPTIONS=", ...self, "term"];
}

/**
 * The terminal command of a bridge given a fixed token: a launcher file only this user can read
 * (`<state>/term`, 0700 in a 0700 folder) that carries the bridge's own settings and runs `term`.
 * The command the terminal tab shows is the file's path, so the token is never typed, shown or
 * left in a shell's history. None when the file cannot be written.
 */
export function terminalLauncher(env: Record<string, string | undefined>, stateDir: string, self = selfCommand()): string | undefined {
  if (!env.CMUX_CLOUD_V2_TOKEN) return undefined;
  const file = join(stateDir, "term");
  const named: Record<string, string | undefined> = { ...env, CMUX_CLOUD_V2_URL: controlPlaneUrl(env) };
  const vars = ["CMUX_CLOUD_V2_URL", "CMUX_CLOUD_V2_TOKEN", "CMUX_CLOUD_V2_TEAM", "CMUX_CLOUD_V2_STATE", "CMUX_BUILD_SPACE"].flatMap((k) => (named[k] ? [`export ${k}=${sh(named[k]!)}`] : []));
  try {
    mkdirSync(stateDir, { recursive: true, mode: 0o700 });
    writeFileSync(file, ["#!/bin/sh", "# Written by the cmux Cloud v2 bridge: opens a machine's terminal with the bridge's settings.", ...vars, "unset BUN_OPTIONS CMUX_CLOUD_V2_TOKEN_COMMAND", `exec ${self} term --clear "$@"`, ""].join("\n"), { mode: 0o700 });
    chmodSync(file, 0o700);
    return sh(file);
  } catch {
    return undefined;
  }
}
