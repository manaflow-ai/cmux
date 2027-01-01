import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import type { AgentKind } from "@cloud-ts/protocol";
import { MODEL_ROUTE_THREAD_ENV, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";

// The harness registry: one entry per ACP harness. Adding a harness is adding an entry here
// (and its id to AgentKind in the protocol); nothing else is per harness.
//
// Commands and versions follow what cmux runs today: acpmux's harness manifests
// (cmux-tui/crates/acpmux/harnesses/*.toml) and the ACP registry it installs from.

export type AcpKind = Exclude<AgentKind, "echo">;

/** A canonical mode maps to a harness mode id, or to another setting (Codex plans through `collaboration_mode`). */
export type ModeTargetAlias = string | { config: string; value: string; mode?: string };
/** One target, or several in order of preference: the first this adapter's session has (two adapters of one harness name their modes differently). */
export type ModeAlias = ModeTargetAlias | ModeTargetAlias[];

export type Harness = {
  id: AcpKind;
  name: string;
  /** The adapter's argv. `bin` resolves this checkout's node_modules/.bin first, then PATH. */
  command: string[];
  /** Overrides `command` (space separated), e.g. CLOUD_TS_CODEX_ACP="codex-acp". */
  envVar: string;
  /** The adapter package and version cmux pins, for the image build and the docs. */
  pkg?: string;
  /** After a restart, refuse the turn if the adapter cannot reopen the saved session. */
  requireSavedSession?: true;
  /** Composer mode (default, acceptEdits, plan, bypassPermissions) -> this harness's own. */
  modeAliases?: Record<string, ModeAlias>;
  /**
   * For an adapter that takes a session's own environment when the session is made: the `_meta` of `session/new`
   * that carries it. A session with its own env then runs on a process that is already warm instead of one spawned
   * for it. Absent: env is fixed when the adapter is spawned, so such a session gets its own process.
   */
  sessionEnvMeta?: (env: Record<string, string>) => Record<string, unknown>;
  /**
   * Extra argv for an adapter process spawned with a session's own env (never for the warm one, which has none).
   * Only names go on the command line, never a value of the env.
   */
  sessionArgs?: (env: Record<string, string>) => string[];
  /**
   * Its effort picker belongs to the model: a model it does not know (one the model route serves from another
   * provider) has none. An effort asked of such a session is not the harness's to set and is no error; the route
   * names it to the provider.
   */
  effortsByModel?: true;
};

/** The Codex provider a session on the model route runs on: the name is ours, the shape is what cmux launches Codex with on a login of the person's own (acpmux agent_credentials.rs `codex_provider_args`). */
export const CODEX_ROUTE_PROVIDER = "cmux-model-route";
/**
 * Codex reads its provider from ~/.codex/config.toml, which on a Cloud machine names the team's route. A session
 * whose env brings the model route (`OPENAI_BASE_URL` and its route token as `OPENAI_API_KEY`: the person's own
 * login is behind it, on the control plane) is pointed at that route instead, by `-c` overrides. The base URL is not
 * a secret; the token stays in the env, named by `env_key`.
 */
/**
 * The Cloud chat proof's model stub on this machine (acpmux key_check.rs `CI_MODEL_STUB_FILE`, under the agent-auth
 * choice folder): while it names a loopback base, the machine's own Codex config, pointed at the stub, decides the
 * provider, as acpmux already does for its own launches. Without it the route's `-c model_provider` outranked the
 * stub's config.toml once staging routed every session (CLOUD_TS_MODEL_ROUTE on): the proof's made-up ChatGPT login
 * went to the route, Codex failed "Your access token could not be refreshed" and the stub logged no request
 * (run 48545134288). Only `http://127.0.0.1:PORT` or `http://localhost:PORT` counts, so no route leaves the machine.
 */
export const CI_MODEL_STUB_FILE = ".config/cmux/agent-auth/ci-model-stub";

export function ciModelStubBase(home: string): string | null {
  let value: string;
  try {
    value = readFileSync(join(home, CI_MODEL_STUB_FILE), "utf8").trim().replace(/\/+$/, "");
  } catch {
    return null;
  }
  return /^http:\/\/(127\.0\.0\.1|localhost):\d{1,5}$/.test(value) ? value : null;
}

export function codexRouteArgs(env: Record<string, string>, home: string = env.HOME || homedir()): string[] {
  const base = env.OPENAI_BASE_URL;
  if (!base || !env.OPENAI_API_KEY || !/^https?:\/\/[A-Za-z0-9.:\[\]_\/-]+$/.test(base)) return [];
  if (ciModelStubBase(home)) return [];
  const t = `model_providers.${CODEX_ROUTE_PROVIDER}`;
  return [
    `model_provider="${CODEX_ROUTE_PROVIDER}"`,
    `${t}.name="${CODEX_ROUTE_PROVIDER}"`,
    `${t}.base_url="${base.replace(/\/+$/, "")}"`,
    `${t}.env_key="OPENAI_API_KEY"`,
    `${t}.wire_api="responses"`,
    `${t}.requires_openai_auth=false`,
    `${t}.supports_websockets=false`,
    // Names the session's thread to the route, so its usage and its login are that thread's (a header whose
    // variable is unset is not sent).
    `${t}.env_http_headers.${MODEL_ROUTE_THREAD_HEADER}="${MODEL_ROUTE_THREAD_ENV}"`,
  ].flatMap((v) => ["-c", v]);
}

export const HARNESSES: Record<AcpKind, Harness> = {
  claude: {
    id: "claude",
    name: "Claude Code",
    command: ["claude-agent-acp"],
    envVar: "CLOUD_TS_CLAUDE_ACP",
    pkg: "@agentclientprotocol/claude-agent-acp@0.114.0",
    // Its mode ids are the composer's own (default, acceptEdits, plan, bypassPermissions, auto).
    // The adapter starts the session's Claude Code with the adapter's own environment and these on top
    // (`_meta.claudeCode.options.env`, its adapter-command.js), and reads its model route from the same.
    sessionEnvMeta: (env) => ({ claudeCode: { options: { env } } }),
    effortsByModel: true,
  },
  codex: {
    id: "codex",
    name: "Codex",
    command: ["codex-acp"],
    envVar: "CLOUD_TS_CODEX_ACP",
    pkg: "@agentclientprotocol/codex-acp@2.12.1",
    // Two adapters are in use under this name, with their own mode ids: @agentclientprotocol/codex-acp 2.x
    // (read-only, workspace-write, agent, agent-full-access, and plan as a setting) and @zed-industries/codex-acp
    // 0.x, which Cloud machines install (read-only, auto, full-access).
    modeAliases: {
      default: ["agent", "auto"], // "Auto review": asks for what looks unsafe
      acceptEdits: ["workspace-write", "auto"],
      bypassPermissions: ["agent-full-access", "full-access"],
      plan: [{ config: "collaboration_mode", value: "plan" }, "read-only"],
    },
    sessionArgs: (env) => codexRouteArgs(env),
  },
  gemini: {
    id: "gemini",
    name: "Gemini CLI",
    command: ["gemini", "--acp"],
    envVar: "CLOUD_TS_GEMINI_ACP",
    pkg: "@google/gemini-cli@0.71.1",
    requireSavedSession: true,
    modeAliases: { acceptEdits: "autoEdit", bypassPermissions: "yolo" },
  },
  opencode: {
    id: "opencode",
    name: "OpenCode",
    command: ["opencode", "acp"],
    envVar: "CLOUD_TS_OPENCODE_ACP",
    modeAliases: { default: "build" },
  },
  pi: { id: "pi", name: "Pi", command: ["pi-acp"], envVar: "CLOUD_TS_PI_ACP", pkg: "pi-acp@0.0.35" },
  cursor: { id: "cursor", name: "Cursor", command: ["cursor-agent", "acp"], envVar: "CLOUD_TS_CURSOR_ACP" },
  antigravity: { id: "antigravity", name: "Antigravity", command: ["agy", "acp"], envVar: "CLOUD_TS_ANTIGRAVITY_ACP", requireSavedSession: true },
  hermes: { id: "hermes", name: "Hermes Agent", command: ["hermes", "acp"], envVar: "CLOUD_TS_HERMES_ACP" },
  openclaw: { id: "openclaw", name: "OpenClaw", command: ["openclaw", "acp"], envVar: "CLOUD_TS_OPENCLAW_ACP" },
  muse: { id: "muse", name: "Muse Code", command: ["muse-acp"], envVar: "CLOUD_TS_MUSE_ACP" },
};

/** A picker family can include harnesses with incompatible session stores. */
export function incompatibleHarness(a: string, b: string): boolean {
  return a !== b && !!(HARNESSES[a as AcpKind]?.requireSavedSession || HARNESSES[b as AcpKind]?.requireSavedSession);
}

export const ACP_KINDS = Object.keys(HARNESSES) as AcpKind[];

/** The adapter from this checkout's node_modules when present (development), else from PATH (image). */
function bin(name: string): string {
  const local = resolve(import.meta.dir, "../../../../node_modules/.bin", name);
  return existsSync(local) ? local : name;
}

/** The argv that starts a harness's ACP adapter here. */
export function harnessCommand(h: Harness, env: Record<string, string | undefined> = process.env, sessionEnv?: Record<string, string>): string[] {
  const over = env[h.envVar];
  const base = over ? over.split(" ").filter(Boolean) : [bin(h.command[0]!), ...h.command.slice(1)];
  return sessionEnv && h.sessionArgs ? [...base, ...h.sessionArgs(sessionEnv)] : base;
}

/** True when the adapter's program exists on this machine. */
export function harnessAvailable(h: Harness, env: Record<string, string | undefined> = process.env): boolean {
  const prog = harnessCommand(h, env)[0]!;
  return prog.includes("/") ? existsSync(prog) : !!Bun.which(prog, { PATH: env.PATH ?? process.env.PATH ?? "" });
}
