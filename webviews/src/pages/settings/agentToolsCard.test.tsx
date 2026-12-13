// Agents > Agents on This Mac, under the agents.cmuxMcp choice row (on by default): one list of every
// coding agent cmux knows (installed ones first; the rest behind Show All Agents), whether each gets
// cmux's tools when cmux starts it, Turn On (only while off) sets it on, each agent's own outside-cmux
// line copies on a click (or it says why it has none), and only what a click asked for is sent.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { ops, renderPage, settle } = await import("./testing");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="agentTools"]')!;
const states = (element: HTMLElement) =>
  [...element.querySelectorAll<HTMLElement>("[data-agent-tools]")].map(
    (row) => `${row.dataset.agentTools}:${row.dataset.agentToolsState}`,
  );
const button = (element: HTMLElement, action: string) =>
  element.querySelector<HTMLButtonElement>(`[data-agent-tools-action="${action}"]`);

test("the choice row and the card show on Agents; one row per installed agent; showing reads and changes nothing", async () => {
  const page = await renderPage({ path: "/settings/agents" });
  await settle();
  expect(page.container.querySelector('[data-row-key="agents.cmuxMcp"]')).not.toBeNull();
  const element = card(page.container);
  expect(element.textContent).toContain("Agents on This Mac");
  expect(element.textContent).toContain("Agents started inside cmux receive cmux tools automatically.");
  expect(states(element)).toEqual(["claude:terminals", "codex:terminals", "gemini:terminals"]);
  const pill = (id: string) => element.querySelector(`[data-agent-tools="${id}"] .agent-tools-status`)!.textContent;
  expect(pill("claude")).toBe("Active in cmux");
  expect(pill("gemini")).toBe("Active in cmux chats");
  // One list: no second section for the outside-cmux lines.
  expect(element.querySelectorAll("section").length).toBe(1);
  expect(element.textContent).not.toContain("Use cmux Tools Outside cmux");
  expect(button(element, "turnOn")).toBeNull();
  expect(page.provider.agentToolsRuns).toEqual([]);
  expect(ops(page.provider, "cmux.settings.agentTools.run")).toEqual([{ action: "refresh" }]);
  page.unmount();
});

test("agents not on this Mac stay behind Show All Agents, marked Not installed", async () => {
  const page = await renderPage({ path: "/settings/agents" });
  await settle();
  const element = card(page.container);
  expect(states(element)).not.toContain("pi:notInstalled");
  await act(async () => button(element, "showAll")!.click());
  await settle();
  expect(states(element)).toEqual(page.provider.agentTools.rows.map((row) => `${row.id}:${row.state}`));
  expect(element.querySelector('[data-agent-tools="pi"] .agent-tools-status')!.textContent).toBe("Not installed");
  expect(button(element, "showAll")!.textContent).toBe("Show Installed Only");
  await act(async () => button(element, "showAll")!.click());
  await settle();
  expect(states(element)).toEqual(["claude:terminals", "codex:terminals", "gemini:terminals"]);
  expect(page.provider.agentToolsRuns).toEqual([]);
  page.unmount();
});

test("turned off: the agents say so; Turn On sets it on, then they get cmux's tools and the button goes", async () => {
  const page = await renderPage({
    path: "/settings/agents",
    setup: (provider) => {
      provider.agentTools = {
        ...provider.agentTools,
        choice: "off",
        rows: provider.agentTools.rows.map((row) => (row.installed ? { ...row, state: "ready" as const } : row)),
      };
    },
  });
  await settle();
  const element = card(page.container);
  expect(states(element)).toEqual(["claude:ready", "codex:ready", "gemini:ready"]);
  expect(element.textContent).toContain("Off in cmux");
  await act(async () => button(element, "turnOn")!.click());
  await settle();
  expect(page.provider.agentToolsRuns).toEqual([{ action: "turnOn" }]);
  expect(states(element)).toEqual(["claude:terminals", "codex:terminals", "gemini:terminals"]);
  expect(element.textContent).toContain("Active in cmux");
  expect(button(element, "turnOn")).toBeNull();
  page.unmount();
});

test("each agent's Use Outside cmux opens its own line, and Copy copies it with feedback; nothing runs it", async () => {
  const page = await renderPage({ path: "/settings/agents" });
  await settle();
  const element = card(page.container);
  const row = (id: string) => element.querySelector<HTMLElement>(`[data-agent-tools="${id}"]`)!;
  // Closed until asked.
  expect(element.querySelector("[data-agent-tools-manual-line]")).toBeNull();
  const codex = row("codex");
  const toggle = codex.querySelector<HTMLButtonElement>('[data-agent-tools-action="outside"]')!;
  expect(toggle.textContent).toBe("Use Outside cmux");
  expect(toggle.getAttribute("aria-expanded")).toBe("false");
  await act(async () => toggle.click());
  await settle();
  expect(toggle.getAttribute("aria-expanded")).toBe("true");
  const expected = page.provider.agentTools.rows.find((r) => r.id === "codex")!.manual!;
  expect(codex.querySelector("[data-agent-tools-manual-line]")!.textContent).toBe(expected);
  expect(element.querySelectorAll("[data-agent-tools-manual-line]").length).toBe(1);
  const copy = codex.querySelector<HTMLButtonElement>('[data-agent-tools-action="copy"]')!;
  await act(async () => copy.click());
  await settle();
  expect(page.provider.clipboard).toBe(expected);
  expect(copy.textContent).toBe("Copied");
  expect(page.provider.agentToolsRuns).toEqual([]);
  page.unmount();
});

test("an agent whose CLI has no one-line add says why, with nothing to copy", async () => {
  const page = await renderPage({ path: "/settings/agents" });
  await settle();
  const element = card(page.container);
  await act(async () => button(element, "showAll")!.click());
  await settle();
  const pi = element.querySelector<HTMLElement>('[data-agent-tools="pi"]')!;
  await act(async () => pi.querySelector<HTMLButtonElement>('[data-agent-tools-action="outside"]')!.click());
  await settle();
  expect(pi.querySelector("[data-agent-tools-manual-note]")!.textContent).toBe("Pi has no MCP support by design");
  expect(pi.querySelector('[data-agent-tools-action="copy"]')).toBeNull();
  page.unmount();
});

test("an older host, with the lines in one list and only installed rows, still gives each row its line", async () => {
  const page = await renderPage({
    path: "/settings/agents",
    setup: (provider) => {
      provider.agentTools = {
        loaded: true,
        applying: false,
        failed: false,
        rows: [
          { id: "claude", name: "Claude Code", state: "terminals" },
          { id: "codex", name: "Codex", state: "failed" },
        ],
        manual: ["claude mcp add --scope user cmux -- /x/cmux mcp serve", "codex mcp add cmux -- /x/cmux mcp serve"],
      };
    },
  });
  await settle();
  const element = card(page.container);
  expect(states(element)).toEqual(["claude:terminals", "codex:failed"]);
  expect(element.querySelector(".badge-warning")).not.toBeNull();
  expect(button(element, "showAll")).toBeNull();
  const codex = element.querySelector<HTMLElement>('[data-agent-tools="codex"]')!;
  await act(async () => codex.querySelector<HTMLButtonElement>('[data-agent-tools-action="outside"]')!.click());
  await settle();
  expect(codex.querySelector("[data-agent-tools-manual-line]")!.textContent).toBe(
    "codex mcp add cmux -- /x/cmux mcp serve",
  );
  page.unmount();
});

test("an old cmux entry in an agent's own settings shows its remove line, and only a click removes it", async () => {
  const page = await renderPage({
    path: "/settings/agents",
    setup: (provider) => {
      provider.agentTools = {
        ...provider.agentTools,
        rows: [
          { id: "claude", name: "Claude Code", state: "ready", leftover: "claude mcp remove --scope user cmux" },
          { id: "codex", name: "Codex", state: "ready", leftover: null },
        ],
      };
    },
  });
  await settle();
  const element = card(page.container);
  const notice = element.querySelectorAll<HTMLElement>("[data-agent-tools-leftover]");
  expect(notice.length).toBe(1);
  expect(notice[0]!.textContent).toBe("Its own settings have a cmux entry, used outside cmux.");
  expect(element.querySelector("[data-agent-tools-leftover-line]")!.textContent).toBe(
    "claude mcp remove --scope user cmux",
  );
  // Showing removes nothing.
  expect(page.provider.agentToolsRuns).toEqual([]);
  await act(async () => button(element, "removeLeftover")!.click());
  await settle();
  expect(page.provider.agentToolsRuns).toEqual([{ action: "removeLeftover", id: "claude" }]);
  expect(element.querySelector("[data-agent-tools-leftover]")).toBeNull();
  page.unmount();
});

test("when Remove keeps an entry with settings cmux could not put back, the card says why", async () => {
  const why = "Claude Code's cmux entry has settings cmux would not put back (env API_TOKEN), so it is left as it is.";
  const page = await renderPage({
    path: "/settings/agents",
    setup: (provider) => {
      provider.agentToolsKeeps = why;
      provider.agentTools = {
        ...provider.agentTools,
        rows: [{ id: "claude", name: "Claude Code", state: "ready", leftover: "claude mcp remove --scope user cmux" }],
      };
    },
  });
  await settle();
  const element = card(page.container);
  expect(element.querySelector("[data-agent-tools-note]")).toBeNull();
  await act(async () => button(element, "removeLeftover")!.click());
  await settle();
  expect(element.querySelector("[data-agent-tools-note]")!.textContent).toBe(why);
  // Still listed, still removable once the person has kept what they need.
  expect(element.querySelector("[data-agent-tools-leftover]")).not.toBeNull();
  page.unmount();
});
