// l10n-allow-file: gallery fixtures (sample paths, diffs and CLI words), not shipped UI.
// Settings > Agents > Use cmux in your terminal agents (TerminalAgentsMcpCard), in every state: no agent
// found, some found, all connected, Connect…'s confirm panel with the diff, Connect All's combined panel,
// a write that tested fine, a test that found no running cmux, entries cmux will not touch, and the
// host's problems. `list` is the layout the page ships; `steps-*` is the guided second variant (a new
// design gets two). Light and dark: the gallery's colorScheme (`?colorScheme=dark`).
import { createElement } from "react";
import { componentEntry } from "../../gallery/format";
import type { TerminalMcpLayout, TerminalMcpUi } from "./components/TerminalAgentsMcpCard";
import type { TerminalMcpState } from "./ops";
import {
  MOCK_MCP_CHECK_NO_APP,
  MOCK_MCP_CHECK_OK,
  mockMcpInstalled,
  mockMcpPreview,
  mockMcpRow,
  mockTerminalMcpSomeDetected,
  mockTerminalMcpState,
} from "./terminalMcpFixtures";

type Props = { state: TerminalMcpState | null; ui?: Partial<TerminalMcpUi>; layout?: TerminalMcpLayout };

const idle: TerminalMcpUi = { confirm: null, preparing: null, working: false, installed: [], copied: null };
const noop = () => {};

async function load() {
  const { installCatalog } = await import("./strings");
  installCatalog((await import("./generated/strings.json")).default);
  const { TerminalAgentsMcpView } = await import("./components/TerminalAgentsMcpCard");
  return function TerminalMcpGallery({ state, ui, layout }: Props) {
    return createElement(
      "section",
      { className: "settings-page", style: { padding: 16 } },
      createElement(TerminalAgentsMcpView, {
        state,
        layout: layout ?? "list",
        ui: { ...idle, ...ui },
        on: {
          onConnect: noop,
          onConnectAll: noop,
          onConfirm: noop,
          onCancel: noop,
          onTest: noop,
          onDisconnect: noop,
          onCopy: noop,
          onRefresh: noop,
        },
      }),
    );
  };
}

const some = mockTerminalMcpSomeDetected();

const allConnected = mockTerminalMcpState(
  [
    mockMcpRow("claude-code", "connected"),
    mockMcpRow("codex", "connected"),
    mockMcpRow("opencode", "connected"),
    mockMcpRow("gemini", "connected"),
    mockMcpRow("cursor", "notInstalled"),
    mockMcpRow("qwen", "notInstalled"),
  ],
  { checks: { "claude-code": MOCK_MCP_CHECK_OK, codex: MOCK_MCP_CHECK_OK } },
);

const previewOpen: TerminalMcpState = { ...some, previews: { codex: mockMcpPreview("codex") } };

const allPreviews: TerminalMcpState = {
  ...some,
  previews: {
    codex: mockMcpPreview("codex"),
    opencode: mockMcpPreview("opencode", "outdated"),
    gemini: mockMcpPreview("gemini"),
  },
};

const installed: TerminalMcpState = {
  ...some,
  agents: some.agents.map((row) => (row.id === "codex" ? mockMcpInstalled(row) : row)),
  checks: { codex: MOCK_MCP_CHECK_OK },
};

export default componentEntry<Props>({
  id: "settings.terminal-mcp",
  title: "Use cmux in your terminal agents",
  area: "Settings",
  height: 900,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/TerminalAgentsMcpCard.tsx"],
  keywords: ["mcp", "terminal agents", "claude code", "codex", "opencode", "gemini", "cursor", "qwen", "connect"],
  load,
  styles: () => Promise.all([import("./page.css"), import("./tailwind.css")]),
  variants: {
    checking: { note: "The first read still running.", props: { state: null } },
    "no-agents": {
      note: "No terminal agent found: what it will pick up once installed, and Refresh.",
      props: { state: mockTerminalMcpState(some.agents.map((row) => mockMcpRow(row.id, "notInstalled"))) },
    },
    "some-detected": {
      note: "Claude Code connected, Codex and Gemini CLI not, OpenCode on another cmux (Update…), Cursor and Qwen Code not found.",
      props: { state: some },
    },
    "all-connected": {
      note: "Every agent found is connected; two already tested.",
      props: { state: allConnected },
    },
    "preview-open": {
      note: "Connect… on Codex: the TOML it adds, the backup, and Connect or Cancel. Nothing written yet.",
      props: { state: previewOpen, ui: { confirm: { kind: "one", id: "codex" } } },
    },
    "preview-claude": {
      note: "Connect… on Claude Code: the diff and the claude mcp add-json line it runs.",
      props: {
        state: {
          ...mockTerminalMcpState([mockMcpRow("claude-code", "absent"), mockMcpRow("codex", "connected")]),
          previews: { "claude-code": mockMcpPreview("claude-code") },
        },
        ui: { confirm: { kind: "one", id: "claude-code" } },
      },
    },
    "connect-all-confirm": {
      note: "Connect All (3): one panel listing each file, the first diff open, the rest collapsed.",
      props: { state: allPreviews, ui: { confirm: { kind: "all", ids: ["codex", "opencode", "gemini"] } } },
    },
    "install-success-verified": {
      note: "Codex just connected: where it was added, when it takes effect, and the test that reached cmux.",
      props: { state: installed, ui: { installed: ["codex"] } },
    },
    "verify-failed-app-not-running": {
      note: "Test on Claude Code with cmux not running: the error and the fix.",
      props: {
        state: { ...some, checks: { "claude-code": MOCK_MCP_CHECK_NO_APP } },
      },
    },
    "foreign-and-unreadable": {
      note: "A cmux entry another tool wrote, and a config cmux cannot parse: no Connect, the reason and the command to copy.",
      props: {
        state: mockTerminalMcpState(
          [
            mockMcpRow("claude-code", "connected"),
            mockMcpRow("codex", "foreign"),
            mockMcpRow("gemini", "unreadable"),
            mockMcpRow("opencode", "notInstalled"),
          ],
          { errors: { codex: "codex: a cmux entry cmux did not write is in the way" } },
        ),
      },
    },
    "problem-unavailable": {
      note: "A build without the bundled cmux CLI.",
      props: { state: mockTerminalMcpState([], { problem: "unavailable" }) },
    },
    "problem-failed": {
      note: "cmux mcp status did not answer.",
      props: { state: mockTerminalMcpState([], { problem: "failed" }) },
    },
    "steps-some-detected": {
      note: "Second variant (gallery only): the same agents as three steps, Detect, Review and connect, Test.",
      props: { state: { ...some, checks: { "claude-code": MOCK_MCP_CHECK_OK } }, layout: "steps" },
    },
    "steps-all-connected": {
      note: "Second variant: every step done, each agent's test result in step 3.",
      props: {
        state: {
          ...allConnected,
          checks: {
            "claude-code": MOCK_MCP_CHECK_OK,
            codex: MOCK_MCP_CHECK_OK,
            opencode: MOCK_MCP_CHECK_OK,
            gemini: { ...MOCK_MCP_CHECK_OK, ms: 210 },
          },
        },
        layout: "steps",
      },
    },
    "steps-preview-open": {
      note: "Second variant: Connect… on Codex inside step 2.",
      props: { state: previewOpen, ui: { confirm: { kind: "one", id: "codex" } }, layout: "steps" },
    },
  },
});
