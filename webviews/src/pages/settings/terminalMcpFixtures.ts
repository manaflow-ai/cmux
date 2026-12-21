// l10n-allow-file: mock fixtures (sample paths, diffs and CLI words), not shipped UI.
// Settings > Agents > Use cmux in your terminal agents: the mock host's `cmux mcp` answers, shared by
// mockProvider.ts (tests, dev server) and terminalMcp.gallery.ts. Pure data: no DOM, no store.
import type {
  McpAgentId,
  McpAgentRow,
  McpAgentState,
  McpCheck,
  McpPreview,
  TerminalMcpRun,
  TerminalMcpState,
} from "./ops";

/** The cmux binary the entry runs, as an installed cmux NEXT has it. */
export const MOCK_CMUX_BIN = "/Applications/cmux NEXT.app/Contents/Resources/bin/cmux";
/** Another cmux's binary: an entry that runs it is `outdated`. */
const OLD_CMUX_BIN = "/Applications/cmux.app/Contents/Resources/bin/cmux";

type AgentFacts = { name: string; cli: string; config: string; detail: string };

const FACTS: Record<McpAgentId, AgentFacts> = {
  "claude-code": {
    name: "Claude Code",
    cli: "/opt/homebrew/bin/claude",
    config: "~/.claude.json",
    detail: "new Claude Code sessions have it",
  },
  codex: {
    name: "Codex",
    cli: "/opt/homebrew/bin/codex",
    config: "~/.codex/config.toml",
    detail: "new Codex sessions have it",
  },
  opencode: {
    name: "OpenCode",
    cli: "/Users/you/.opencode/bin/opencode",
    config: "~/.config/opencode/opencode.json",
    detail: "restart OpenCode to use it",
  },
  gemini: {
    name: "Gemini CLI",
    cli: "/opt/homebrew/bin/gemini",
    config: "~/.gemini/settings.json",
    detail: "new Gemini CLI sessions have it",
  },
  cursor: {
    name: "Cursor",
    cli: "/usr/local/bin/cursor-agent",
    config: "~/.cursor/mcp.json",
    detail: "Cursor picks it up within a few seconds",
  },
  qwen: {
    name: "Qwen Code",
    cli: "/opt/homebrew/bin/qwen",
    config: "~/.qwen/settings.json",
    detail: "new Qwen Code sessions have it",
  },
};

export const MCP_AGENT_IDS: readonly McpAgentId[] = ["claude-code", "codex", "opencode", "gemini", "cursor", "qwen"];

/** One row in `state`, as `cmux --json mcp status` reports it. */
export function mockMcpRow(id: McpAgentId, state: McpAgentState, extra: Partial<McpAgentRow> = {}): McpAgentRow {
  const facts = FACTS[id];
  const detail =
    state === "foreign"
      ? `${facts.config} has a cmux server cmux did not write (command: npx cmux-mcp)`
      : state === "unreadable"
        ? `${facts.config}: expected value at line 12 column 3`
        : null;
  return {
    id,
    name: facts.name,
    cli: state === "notInstalled" ? null : facts.cli,
    config: facts.config,
    state,
    detail,
    command: `cmux mcp install ${id}`,
    ...extra,
  };
}

const jsonEntry = (indent: string) =>
  [
    `${indent}"cmux": {`,
    `${indent}  "command": "${MOCK_CMUX_BIN}",`,
    `${indent}  "args": ["mcp", "serve"]`,
    `${indent}}`,
  ].map((line) => `+${line}`);

/** The dry-run diff `cmux mcp install <id> --dry-run` prints for an agent in `state`. */
export function mockMcpPreview(id: McpAgentId, state: McpAgentState = "absent"): McpPreview {
  const file = FACTS[id].config;
  const head = [`--- ${file}`, `+++ ${file}`];
  switch (id) {
    case "codex":
      return {
        file,
        command: null,
        diff: [
          ...head,
          "@@ -4,3 +4,7 @@",
          " [mcp_servers.linear]",
          ' command = "npx"',
          ' args = ["-y", "@linear/mcp"]',
          "+",
          "+[mcp_servers.cmux]",
          `+command = "${MOCK_CMUX_BIN}"`,
          '+args = ["mcp", "serve"]',
        ].join("\n"),
      };
    case "opencode":
      return {
        file,
        command: null,
        diff:
          state === "outdated"
            ? [
                ...head,
                "@@ -3,7 +3,7 @@",
                '   "mcp": {',
                '     "cmux": {',
                '       "type": "local",',
                `-      "command": ["${OLD_CMUX_BIN}", "mcp", "serve"],`,
                `+      "command": ["${MOCK_CMUX_BIN}", "mcp", "serve"],`,
                '       "enabled": true',
                "     }",
                "   }",
              ].join("\n")
            : [
                ...head,
                "@@ -1,4 +1,11 @@",
                " {",
                '   "$schema": "https://opencode.ai/config.json",',
                '-  "theme": "system"',
                '+  "theme": "system",',
                '+  "mcp": {',
                '+    "cmux": {',
                '+      "type": "local",',
                `+      "command": ["${MOCK_CMUX_BIN}", "mcp", "serve"],`,
                '+      "enabled": true',
                "+    }",
                "+  }",
                " }",
              ].join("\n"),
      };
    case "claude-code":
      return {
        file,
        command: `claude mcp add-json --scope user cmux '{"command":"${MOCK_CMUX_BIN}","args":["mcp","serve"]}'`,
        diff: [
          ...head,
          "@@ -18,6 +18,10 @@",
          '   "mcpServers": {',
          '     "linear": {',
          '       "command": "npx",',
          '       "args": ["-y", "@linear/mcp"]',
          "-    }",
          "+    },",
          ...jsonEntry("    "),
          "   }",
        ].join("\n"),
      };
    default:
      // Gemini CLI, Cursor and Qwen Code: `mcpServers.cmux` {command, args}.
      return {
        file,
        command: null,
        diff: [
          ...head,
          "@@ -1,3 +1,8 @@",
          " {",
          '-  "theme": "Default"',
          '+  "theme": "Default",',
          '+  "mcpServers": {',
          ...jsonEntry("    "),
          "+  }",
          " }",
        ].join("\n"),
      };
  }
}

/** What an install writes for `row`: connected, with the backup and the CLI's words. */
export function mockMcpInstalled(row: McpAgentRow): McpAgentRow {
  const facts = FACTS[row.id];
  return {
    ...row,
    state: "connected",
    changed: true,
    detail: facts.detail,
    preview: mockMcpPreview(row.id, row.state),
    backup: `${row.config}.cmux-backup`,
  };
}

/** A verify that reached cmux. */
// motion-allow: a measured round trip in milliseconds, not an animation.
export const MOCK_MCP_CHECK_OK: McpCheck = { ok: true, tools: 2, app: true, ms: 120, error: null };
/** A verify whose server started but found no running cmux. */
export const MOCK_MCP_CHECK_NO_APP: McpCheck = {
  ok: false,
  tools: 2,
  app: false,
  ms: 340,
  error: "cmux is not running",
};

/** The card's state with these rows (nothing previewed, tested or refused). */
export function mockTerminalMcpState(agents: McpAgentRow[], extra: Partial<TerminalMcpState> = {}): TerminalMcpState {
  return {
    loading: false,
    problem: null,
    server: { command: MOCK_CMUX_BIN, args: ["mcp", "serve"] },
    agents,
    previews: {},
    checks: {},
    errors: {},
    busy: null,
    manual: "cmux mcp install",
    ...extra,
  };
}

/** Claude Code connected, Codex and Gemini CLI not, OpenCode on another cmux, Cursor and Qwen Code absent. */
export function mockTerminalMcpSomeDetected(): TerminalMcpState {
  return mockTerminalMcpState([
    mockMcpRow("claude-code", "connected"),
    mockMcpRow("codex", "absent"),
    mockMcpRow("opencode", "outdated"),
    mockMcpRow("gemini", "absent"),
    mockMcpRow("cursor", "notInstalled"),
    mockMcpRow("qwen", "notInstalled"),
  ]);
}

/** The mock host's `cmux.settings.terminalMcp.run`: the state after `run`, as the Swift relay answers
 * it. Install writes only absent or outdated rows (foreign and unreadable are refused per agent),
 * uninstall leaves the row absent, preview fills `previews[id]`, verify fills `checks[id]`. */
export function runMockTerminalMcp(
  state: TerminalMcpState,
  run: TerminalMcpRun,
  check: McpCheck = MOCK_MCP_CHECK_OK,
): TerminalMcpState {
  const row = (id: string) => state.agents.find((agent) => agent.id === id);
  const errors: Record<string, string> = {};
  switch (run.action) {
    case "refresh":
      // A refresh drops the last write's words, as a fresh `mcp status` does.
      return {
        ...state,
        busy: null,
        agents: state.agents.map((agent) => {
          const fresh: McpAgentRow = { ...agent };
          delete fresh.changed;
          delete fresh.preview;
          delete fresh.backup;
          if (fresh.state !== "foreign" && fresh.state !== "unreadable") fresh.detail = null;
          return fresh;
        }),
      };
    case "preview": {
      const target = row(run.id);
      if (!target || (target.state !== "absent" && target.state !== "outdated")) {
        return { ...state, errors: { [run.id]: `${run.id}: nothing to change` } };
      }
      return {
        ...state,
        errors,
        previews: { ...state.previews, [run.id]: mockMcpPreview(target.id, target.state) },
      };
    }
    case "install": {
      const previews = { ...state.previews };
      const agents = state.agents.map((agent) => {
        if (!run.ids.includes(agent.id)) return agent;
        if (agent.state === "absent" || agent.state === "outdated") {
          delete previews[agent.id];
          return mockMcpInstalled(agent);
        }
        if (agent.state === "foreign") errors[agent.id] = "a cmux entry cmux did not write is in the way";
        if (agent.state === "unreadable") errors[agent.id] = agent.detail ?? "config unreadable";
        return agent;
      });
      return { ...state, agents, previews, errors, busy: null };
    }
    case "uninstall": {
      const checks = { ...state.checks };
      delete checks[run.id];
      const agents = state.agents.map((agent) =>
        agent.id === run.id && (agent.state === "connected" || agent.state === "outdated")
          ? {
              ...agent,
              state: "absent" as const,
              changed: true,
              detail: null,
              preview: null,
              backup: `${agent.config}.cmux-backup`,
            }
          : agent,
      );
      return { ...state, agents, checks, errors, busy: null };
    }
    case "verify":
      return { ...state, errors, checks: { ...state.checks, [run.id]: check }, busy: null };
  }
}
