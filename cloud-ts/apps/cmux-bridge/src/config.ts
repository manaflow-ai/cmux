import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { AgentKind, MachineSize } from "@cloud-ts/protocol";
import { tokenCommand } from "./auth.ts";
import type { BridgeOptions } from "./bridge.ts";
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
 * CMUX_CLOUD_V2_DEV_URL, or the local one. It never falls through to production, so a build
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
 * unless CMUX_CLOUD_V2_TERM_COMMAND names one (`terminalLauncher` is its way).
 */
export function terminalCommand(env: Record<string, string | undefined>, bun = process.execPath, compiled = COMPILED): string | undefined {
  if (env.CMUX_CLOUD_V2_TERM_COMMAND) return env.CMUX_CLOUD_V2_TERM_COMMAND;
  if (env.CMUX_CLOUD_V2_TOKEN) return undefined;
  // The control plane this bridge resolved (`controlPlaneUrl`), named outright: the terminal tab's
  // own environment must not pick another one.
  const named: Record<string, string | undefined> = { ...env, CMUX_CLOUD_V2_URL: controlPlaneUrl(env) };
  const vars = ["CMUX_CLOUD_V2_URL", "CMUX_CLOUD_V2_TOKEN_COMMAND", "CMUX_CLOUD_V2_TEAM", "CMUX_BUILD_SPACE"].flatMap((k) => (named[k] ? [`${k}=${sh(named[k]!)}`] : []));
  return ["env", ...vars, "BUN_OPTIONS=", selfCommand(bun, compiled), "term"].join(" ");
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
    writeFileSync(file, ["#!/bin/sh", "# Written by the cmux Cloud v2 bridge: opens a machine's terminal with the bridge's settings.", ...vars, "unset BUN_OPTIONS CMUX_CLOUD_V2_TOKEN_COMMAND", `exec ${self} term "$@"`, ""].join("\n"), { mode: 0o700 });
    chmodSync(file, 0o700);
    return sh(file);
  } catch {
    return undefined;
  }
}
