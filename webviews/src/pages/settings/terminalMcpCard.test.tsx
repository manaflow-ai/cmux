// Agents > Use cmux in your terminal agents: one row per agent found, Connect… shows the change (a
// dry-run diff) and writes only on the panel's Connect, which then tests the entry; Disconnect sends
// uninstall; an agent with a cmux entry cmux did not write offers no Connect, only the command; with
// no agent found the card says what it will pick up.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { ops, renderCard, renderPage, settle } = await import("./testing");
const { TerminalAgentsMcpCard } = await import("./components/TerminalAgentsMcpCard");
const { mockMcpRow, mockTerminalMcpState } = await import("./terminalMcpFixtures");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="terminalMcp"]')!;
const rows = (element: HTMLElement) =>
  [...element.querySelectorAll<HTMLElement>("[data-terminal-mcp]")].map(
    (row) => `${row.dataset.terminalMcp}:${row.dataset.terminalMcpState}`,
  );
const actions = (element: HTMLElement, id: string) =>
  [...element.querySelectorAll<HTMLElement>(`[data-terminal-mcp="${id}"] [data-terminal-mcp-action]`)].map(
    (button) => button.dataset.terminalMcpAction,
  );
const press = async (element: HTMLElement, selector: string) => {
  const button = element.querySelector<HTMLButtonElement>(selector);
  if (!button) throw new Error(`no ${selector}`);
  await act(async () => button.click());
  await settle();
};

test("it lists each agent found with its state, reads on showing and writes nothing", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />);
  await settle();
  const element = card(page.container);
  expect(element.textContent).toContain("Use cmux in your terminal agents");
  expect(rows(element)).toEqual(["claude-code:connected", "codex:absent", "opencode:outdated", "gemini:absent"]);
  expect(element.querySelector("[data-terminal-mcp-count]")!.getAttribute("data-terminal-mcp-count")).toBe("1/4");
  expect(element.querySelector('[data-terminal-mcp-action="connectAll"]')!.textContent).toBe("Connect All (3)");
  expect(element.querySelector("[data-terminal-mcp-not-found]")!.textContent).toContain("Cursor, Qwen Code");
  expect(actions(element, "claude-code")).toEqual(["test", "disconnect"]);
  expect(actions(element, "codex")).toEqual(["connect"]);
  expect(actions(element, "opencode")).toEqual(["update"]);
  const codex = element.querySelector<HTMLElement>('[data-terminal-mcp="codex"]')!;
  expect(codex.textContent).toContain("/opt/homebrew/bin/codex");
  expect(codex.textContent).toContain("~/.codex/config.toml");
  expect(ops(page.provider, "cmux.settings.terminalMcp.run")).toEqual([{ action: "refresh" }]);
  expect(page.provider.terminalMcpRuns).toEqual([]);
  page.unmount();
});

test("Connect… shows the diff first and installs only on the panel's Connect, then tests it", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />);
  await settle();
  const element = card(page.container);
  await press(element, '[data-terminal-mcp="codex"] [data-terminal-mcp-action="connect"]');
  expect(page.provider.terminalMcpRuns).toEqual([{ action: "preview", id: "codex" }]);
  const panel = element.querySelector<HTMLElement>('[data-terminal-mcp-confirm="codex"]')!;
  expect(panel.textContent).toContain("~/.codex/config.toml");
  const added = [...panel.querySelectorAll<HTMLElement>('[data-diff="add"]')].map((line) => line.textContent);
  expect(added).toContain("+[mcp_servers.cmux]\n");
  expect(panel.querySelector("[data-terminal-mcp-backup]")!.textContent).toContain("~/.codex/config.toml.cmux-backup");
  // Still nothing written: the row is as it was.
  expect(rows(element)).toContain("codex:absent");
  await press(panel, '[data-terminal-mcp-action="confirm"]');
  expect(page.provider.terminalMcpRuns).toEqual([
    { action: "preview", id: "codex" },
    { action: "install", ids: ["codex"] },
    { action: "verify", id: "codex" },
  ]);
  expect(rows(element)).toContain("codex:connected");
  expect(element.querySelector('[data-terminal-mcp-confirm="codex"]')).toBeNull();
  expect(element.querySelector('[data-terminal-mcp-installed="codex"]')!.textContent).toContain(
    "New Codex sessions have it.",
  );
  const check = element.querySelector<HTMLElement>('[data-terminal-mcp="codex"] [data-terminal-mcp-check]')!;
  expect(check.dataset.terminalMcpCheck).toBe("ok");
  expect(check.textContent).toContain("120");
  page.unmount();
});

test("Cancel closes the panel without writing; Claude Code's change names its claude command", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />, {
    setup: (provider) => {
      provider.terminalMcp = mockTerminalMcpState([mockMcpRow("claude-code", "absent")]);
    },
  });
  await settle();
  const element = card(page.container);
  await press(element, '[data-terminal-mcp="claude-code"] [data-terminal-mcp-action="connect"]');
  expect(element.querySelector("[data-terminal-mcp-command]")!.textContent).toContain(
    "claude mcp add-json --scope user cmux",
  );
  await press(element, '[data-terminal-mcp-action="cancel"]');
  expect(element.querySelector("[data-terminal-mcp-confirm]")).toBeNull();
  expect(page.provider.terminalMcpRuns).toEqual([{ action: "preview", id: "claude-code" }]);
  page.unmount();
});

test("Connect All previews every file in one panel, then installs them together", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />);
  await settle();
  const element = card(page.container);
  await press(element, '[data-terminal-mcp-action="connectAll"]');
  const panel = element.querySelector<HTMLElement>('[data-terminal-mcp-confirm="all"]')!;
  expect(
    [...panel.querySelectorAll<HTMLElement>("[data-terminal-mcp-all-item]")].map(
      (item) => item.dataset.terminalMcpAllItem,
    ),
  ).toEqual(["codex", "opencode", "gemini"]);
  expect(page.provider.terminalMcpRuns.every((run) => run.action === "preview")).toBe(true);
  await press(panel, '[data-terminal-mcp-action="confirm"]');
  expect(page.provider.terminalMcpRuns).toContainEqual({ action: "install", ids: ["codex", "opencode", "gemini"] });
  expect(rows(element)).toEqual(["claude-code:connected", "codex:connected", "opencode:connected", "gemini:connected"]);
  page.unmount();
});

test("Disconnect sends uninstall for that agent", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />);
  await settle();
  const element = card(page.container);
  await press(element, '[data-terminal-mcp="claude-code"] [data-terminal-mcp-action="disconnect"]');
  expect(page.provider.terminalMcpRuns).toEqual([{ action: "uninstall", id: "claude-code" }]);
  expect(rows(element)).toContain("claude-code:absent");
  page.unmount();
});

test("a verify that finds no running cmux says how to fix it", async () => {
  const { MOCK_MCP_CHECK_NO_APP } = await import("./terminalMcpFixtures");
  const page = await renderCard(<TerminalAgentsMcpCard />, {
    setup: (provider) => {
      provider.terminalMcpCheck = MOCK_MCP_CHECK_NO_APP;
    },
  });
  await settle();
  const element = card(page.container);
  await press(element, '[data-terminal-mcp="claude-code"] [data-terminal-mcp-action="test"]');
  const check = element.querySelector<HTMLElement>('[data-terminal-mcp="claude-code"] [data-terminal-mcp-check]')!;
  expect(check.dataset.terminalMcpCheck).toBe("noApp");
  expect(check.textContent).toContain("Open cmux, then Test again.");
  page.unmount();
});

test("a cmux entry cmux did not write, or a file it cannot read, offers no Connect, only the command", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />, {
    setup: (provider) => {
      provider.terminalMcp = mockTerminalMcpState([mockMcpRow("codex", "foreign"), mockMcpRow("gemini", "unreadable")]);
    },
  });
  await settle();
  const element = card(page.container);
  expect(actions(element, "codex")).toEqual([]);
  expect(actions(element, "gemini")).toEqual([]);
  expect(element.querySelector('[data-terminal-mcp-action="connectAll"]')).toBeNull();
  const codex = element.querySelector<HTMLElement>('[data-terminal-mcp="codex"]')!;
  expect(codex.querySelector("[data-terminal-mcp-why]")!.textContent).toContain("Another server named cmux");
  // A blocked row says how to clear the way, never a command that would refuse.
  expect(codex.querySelector("[data-terminal-mcp-fix]")!.textContent).toContain("Remove or rename that entry");
  expect(codex.textContent).not.toContain("cmux mcp install codex");
  const gemini = element.querySelector<HTMLElement>('[data-terminal-mcp="gemini"]')!;
  expect(gemini.querySelector("[data-terminal-mcp-fix]")!.textContent).toContain("Fix the file");
  // Neither row is connectable, so the footer example is the generic placeholder.
  expect(element.querySelector("[data-terminal-mcp-verify-example]")!.textContent).toBe("cmux mcp verify AGENT");
  expect(page.provider.terminalMcpRuns).toEqual([]);
  page.unmount();
});

test("with no agent found it names the agents it will pick up, and Refresh reads again", async () => {
  const page = await renderCard(<TerminalAgentsMcpCard />, {
    setup: (provider) => {
      provider.terminalMcp = mockTerminalMcpState([mockMcpRow("codex", "notInstalled")]);
    },
  });
  await settle();
  const element = card(page.container);
  const empty = element.querySelector<HTMLElement>("[data-terminal-mcp-empty]")!;
  expect(empty.textContent).toContain("Qwen Code");
  expect(element.querySelector("[data-terminal-mcp]")).toBeNull();
  await press(empty, '[data-terminal-mcp-action="refresh"]');
  expect(ops(page.provider, "cmux.settings.terminalMcp.run")).toEqual([{ action: "refresh" }, { action: "refresh" }]);
  page.unmount();
});

test("it is the Agents page's first card, and agents.terminalMcp lands on it", async () => {
  const page = await renderPage({ path: "/settings/agents?focus=agents.terminalMcp" });
  await settle();
  const section = page.container.querySelector<HTMLElement>('[data-section="agents"]')!;
  const first = section.querySelector<HTMLElement>("[data-card-slot]")!;
  expect(first.dataset.cardSlot).toBe("terminalMcp");
  expect(card(page.container)).not.toBeNull();
  const { resolveSettingsLink } = await import("./settingsLinks");
  expect(resolveSettingsLink("agents", "agents.terminalMcp")).toMatchObject({
    section: "agents",
    card: "terminalMcp",
    target: '[data-card-slot="terminalMcp"]',
  });
  page.unmount();
});
