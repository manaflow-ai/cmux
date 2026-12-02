import { homedir } from "node:os";
import { join } from "node:path";
import type { AgentKind, MachineSize } from "@cloud-ts/protocol";
import { tokenCommand } from "./auth.ts";
import type { BridgeOptions } from "./bridge.ts";

/** The harness id cmux knows the bridge by. The composer page looks for exactly this id. */
export const HARNESS_ID = "cloud-v2";

export const DEFAULT_URL = "http://127.0.0.1:4780";

/**
 * The bridge's settings, from the environment the harness profile gives it:
 * CMUX_CLOUD_V2_URL, CMUX_CLOUD_V2_TOKEN (the control plane and its bearer token: an API token
 * or the cmux account's JWT), CMUX_CLOUD_V2_TOKEN_COMMAND (with no token: a JSON argv that prints
 * the cmux account's token, `["cmux","--json","auth","token"]`; auth.ts), CMUX_CLOUD_V2_TEAM (the team to act in; default the token's own),
 * CMUX_CLOUD_V2_AGENT (claude), CMUX_CLOUD_V2_SIZE (sm), CMUX_CLOUD_V2_MODELS (a,b,c),
 * CMUX_CLOUD_V2_STATE (~/.cmux/cloud-v2), CMUX_CLOUD_V2_DEBUG (a log file path).
 */
export function optionsFromEnv(env: Record<string, string | undefined> = process.env): BridgeOptions {
  const stateDir = env.CMUX_CLOUD_V2_STATE || join(homedir(), ".cmux", "cloud-v2");
  return {
    baseUrl: (env.CMUX_CLOUD_V2_URL || DEFAULT_URL).replace(/\/+$/, ""),
    token: env.CMUX_CLOUD_V2_TOKEN || undefined,
    team: env.CMUX_CLOUD_V2_TEAM || undefined,
    tokenCommand: tokenCommand(env.CMUX_CLOUD_V2_TOKEN_COMMAND),
    terminalCommand: terminalCommand(env),
    agent: (env.CMUX_CLOUD_V2_AGENT || "claude") as AgentKind,
    size: (env.CMUX_CLOUD_V2_SIZE || "sm") as MachineSize,
    statePath: join(stateDir, "sessions.json"),
    models: (env.CMUX_CLOUD_V2_MODELS || "").split(",").filter(Boolean),
  };
}

const sh = (s: string) => `'${s.replaceAll("'", "'\\''")}'`;

/**
 * The shell command that opens a machine's terminal (cli.ts `term`), less the thread it names:
 * what the chat's terminal button runs in a cmux terminal tab. It carries where the control plane
 * is and how to sign in by command, never a token: a bridge given a fixed token has no terminal
 * command unless CMUX_CLOUD_V2_TERM_COMMAND names one.
 */
export function terminalCommand(env: Record<string, string | undefined>, bun = process.execPath): string | undefined {
  if (env.CMUX_CLOUD_V2_TERM_COMMAND) return env.CMUX_CLOUD_V2_TERM_COMMAND;
  if (env.CMUX_CLOUD_V2_TOKEN) return undefined;
  const vars = ["CMUX_CLOUD_V2_URL", "CMUX_CLOUD_V2_TOKEN_COMMAND", "CMUX_CLOUD_V2_TEAM"].flatMap((k) => (env[k] ? [`${k}=${sh(env[k]!)}`] : []));
  return ["env", ...vars, "BUN_OPTIONS=", sh(bun), sh(join(import.meta.dir, "cli.ts")), "term"].join(" ");
}
