import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import type { AgentKind, MachineSize } from "@cloud-ts/protocol";
import { type RunTokenCommand, parseMinted, runCommand, tokenCommand } from "./auth.ts";
import type { BridgeOptions } from "./bridge.ts";
import { sharedProxyFile, startShared } from "./browser-shared.ts";
import { credentialsCommand } from "./model-login.ts";

/** The harness id cmux knows the bridge by. The composer page looks for exactly this id. */
export const HARNESS_ID = "cloud-v2";

/**
 * PLACEHOLDER: the hosted Cloud v2 control plane every shipped build talks to. No hosted backend
 * exists yet and where it runs is not decided, so this is a name that never resolves (RFC 2606
 * `.invalid`): a shipped build says Cloud is not available yet (`backendMissing`) instead of
 * reaching anything. Replace this one value when the backend is deployed; nothing else names it.
 */
export const PRODUCTION_URL = "https://cloud-v2.cmux.invalid";

/** A control plane run on this computer (`bun run dev` in cloud-ts): where a dev build looks. */
export const LOCAL_URL = "http://127.0.0.1:4780";

/** The local control plane: what `cmux-cloud-v2 enable` writes with no --url. */
export const DEFAULT_URL = LOCAL_URL;

/**
 * The control plane this bridge talks to. CMUX_CLOUD_V2_URL names it outright. Else a tagged dev
 * build (the app names its build space to its children as CMUX_BUILD_SPACE) uses its own:
 * CMUX_CLOUD_V2_DEV_URL, or the local one (`backendEnv` names the hosted one of a development or
 * staging account first). It never falls through to production, so a build
 * under test cannot read or change real Cloud data
 * (skills/cmux-dev-workflow/references/dev-build-spaces.md). Every other build: production.
 */
export function controlPlaneUrl(env: Record<string, string | undefined> = process.env): string {
  const named = env.CMUX_CLOUD_V2_URL?.trim();
  const url = named || (devBuild(env) ? env.CMUX_CLOUD_V2_DEV_URL?.trim() || LOCAL_URL : PRODUCTION_URL);
  return url.replace(/\/+$/, "");
}

/**
 * Whether the app that started this bridge is a dev build: it names a build space, or its bundle
 * id is a debug or staging one (a dev build whose launcher passed no space is still not production's).
 */
export function devBuild(env: Record<string, string | undefined> = process.env): boolean {
  if (env.CMUX_BUILD_SPACE?.trim()) return true;
  return /\.(debug|staging)(\.|$)/.test(env.CMUX_BUNDLE_ID?.trim() ?? "");
}

/**
 * The hosted Cloud v2 beside the API an account token is for: a development or staging deployment runs both as
 * Workers of one account (`cmux-api-<env>` and `cmux-cloud-v2-<env>`). None for production, whose Cloud v2 is
 * `PRODUCTION_URL` and nothing else, and for any origin that is not such a deployment.
 */
export function hostedSibling(apiOrigin: string | undefined): string | undefined {
  const m = /^https:\/\/cmux-api-(development|staging)\.([a-z0-9-]{1,63})\.workers\.dev\/?$/.exec(apiOrigin?.trim() ?? "");
  return m ? `https://cmux-cloud-v2-${m[1]}.${m[2]}.workers.dev` : undefined;
}

/** How long the API origin a token command named is kept (`backendEnv`): a bridge starts with every chat. */
const ORIGIN_LIFE_MS = 600_000;

/**
 * `env` with the control plane named for a build whose environment names none.
 *
 * A dev build's launch environment does not reach the bridge (the app's daemon is found running, or starts its
 * agents from the login environment), so a tagged build could be pointed at a backend only by a profile file,
 * and a profile file is not the bundled bridge the daemon hands the person's model login to. What does reach
 * the bridge is how it signs in: the app's own token command, whose answer names the API the account is on
 * (`api_origin`). A development or staging account's Cloud v2 is that API's sibling (`hostedSibling`), and a
 * token for one deployment is good nowhere else, so that is the backend. Asked once per ten minutes per command
 * (kept in `<state>/backend.json`: an origin, never a token).
 *
 * Unchanged: a URL named outright (CMUX_CLOUD_V2_URL, a dev build's CMUX_CLOUD_V2_DEV_URL), a fixed token, a
 * shipped build once production's URL is real, a signed-out cmux, and an account on production (a dev build then
 * stays on the local control plane: it never reaches production's data).
 */
export async function backendEnv(
  env: Record<string, string | undefined> = process.env,
  deps: { run?: RunTokenCommand; now?: () => number; command?: string[] } = {},
): Promise<Record<string, string | undefined>> {
  if (env.CMUX_CLOUD_V2_URL?.trim() || env.CMUX_CLOUD_V2_TOKEN) return env;
  const dev = devBuild(env);
  if (dev ? env.CMUX_CLOUD_V2_DEV_URL?.trim() : !backendMissing(PRODUCTION_URL)) return env;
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
  const url = hostedSibling(apiOrigin);
  return url ? { ...env, CMUX_CLOUD_V2_URL: url } : env;
}

/** `cmux` beside this program (an app bundle keeps both in one folder): how a program started by hand signs in. */
export function cmuxBeside(exe = process.execPath): string[] | undefined {
  const beside = join(dirname(exe), "cmux");
  return existsSync(beside) ? [beside, "--json", "auth", "token"] : undefined;
}

/** Whether `url` is the placeholder: no hosted Cloud v2 to reach. */
export function backendMissing(url: string): boolean {
  return url.replace(/\/+$/, "") === PRODUCTION_URL;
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
export function sharedBrowserFromEnv(env: Record<string, string | undefined> = process.env, self = selfCommand()): { file: string; start: (file: string) => void } | undefined {
  if (env.CMUX_CLOUD_V2_BROWSER_PROXY === "own") return undefined;
  const baseUrl = controlPlaneUrl(env);
  const stateDir = env.CMUX_CLOUD_V2_STATE || join(homedir(), ".cmux", "cloud-v2");
  return {
    file: sharedProxyFile(stateDir, { baseUrl, space: buildSpace(env), team: env.CMUX_CLOUD_V2_TEAM || undefined }),
    start: (file) => startShared(self, file, { ...env, CMUX_CLOUD_V2_URL: baseUrl, BUN_OPTIONS: "" }),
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
