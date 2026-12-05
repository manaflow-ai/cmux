import { existsSync } from "node:fs";
import { resolve } from "node:path";
import type { AgentKind } from "@cloud-ts/protocol";

// The harness registry: one entry per ACP harness. Adding a harness is adding an entry here
// (and its id to AgentKind in the protocol); nothing else is per harness.
//
// Commands and versions follow what cmux runs today: acpmux's harness manifests
// (cmux-tui/crates/acpmux/harnesses/*.toml) and the ACP registry it installs from.

export type AcpKind = Exclude<AgentKind, "echo">;

/** A canonical mode maps to a harness mode id, or to another setting (Codex plans through `collaboration_mode`). */
export type ModeAlias = string | { config: string; value: string; mode?: string };

export type Harness = {
  id: AcpKind;
  name: string;
  /** The adapter's argv. `bin` resolves this checkout's node_modules/.bin first, then PATH. */
  command: string[];
  /** Overrides `command` (space separated), e.g. CLOUD_TS_CODEX_ACP="codex-acp". */
  envVar: string;
  /** The adapter package and version cmux pins, for the image build and the docs. */
  pkg?: string;
  /** Composer mode (default, acceptEdits, plan, bypassPermissions) -> this harness's own. */
  modeAliases?: Record<string, ModeAlias>;
  /**
   * For an adapter that takes a session's own environment when the session is made: the `_meta` of `session/new`
   * that carries it. A session with its own env then runs on a process that is already warm instead of one spawned
   * for it. Absent: env is fixed when the adapter is spawned, so such a session gets its own process.
   */
  sessionEnvMeta?: (env: Record<string, string>) => Record<string, unknown>;
};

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
  },
  codex: {
    id: "codex",
    name: "Codex",
    command: ["codex-acp"],
    envVar: "CLOUD_TS_CODEX_ACP",
    pkg: "@agentclientprotocol/codex-acp@2.12.1",
    modeAliases: {
      default: "agent", // "Auto review": asks for what looks unsafe
      acceptEdits: "workspace-write",
      bypassPermissions: "agent-full-access",
      plan: { config: "collaboration_mode", value: "plan" },
    },
  },
  gemini: {
    id: "gemini",
    name: "Gemini CLI",
    command: ["gemini", "--acp"],
    envVar: "CLOUD_TS_GEMINI_ACP",
    pkg: "@google/gemini-cli@0.71.1",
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
  antigravity: { id: "antigravity", name: "Antigravity", command: ["agy", "acp"], envVar: "CLOUD_TS_ANTIGRAVITY_ACP" },
  hermes: { id: "hermes", name: "Hermes Agent", command: ["hermes", "acp"], envVar: "CLOUD_TS_HERMES_ACP" },
  openclaw: { id: "openclaw", name: "OpenClaw", command: ["openclaw", "acp"], envVar: "CLOUD_TS_OPENCLAW_ACP" },
  muse: { id: "muse", name: "Muse Code", command: ["muse-acp"], envVar: "CLOUD_TS_MUSE_ACP" },
};

export const ACP_KINDS = Object.keys(HARNESSES) as AcpKind[];

/** The adapter from this checkout's node_modules when present (development), else from PATH (image). */
function bin(name: string): string {
  const local = resolve(import.meta.dir, "../../../../node_modules/.bin", name);
  return existsSync(local) ? local : name;
}

/** The argv that starts a harness's ACP adapter here. */
export function harnessCommand(h: Harness, env: Record<string, string | undefined> = process.env): string[] {
  const over = env[h.envVar];
  if (over) return over.split(" ").filter(Boolean);
  return [bin(h.command[0]!), ...h.command.slice(1)];
}

/** True when the adapter's program exists on this machine. */
export function harnessAvailable(h: Harness, env: Record<string, string | undefined> = process.env): boolean {
  const prog = harnessCommand(h, env)[0]!;
  return prog.includes("/") ? existsSync(prog) : !!Bun.which(prog, { PATH: env.PATH ?? process.env.PATH ?? "" });
}
