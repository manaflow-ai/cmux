// l10n-allow-file: test fixture subagent names, commands and chats, not shipped UI.
// Leading Pair composer crown (trayFoldHead.experiment.ts `crown`, SubagentTray.tsx):
// - Opaque recessed crown above the borderless composer (no .ui-glass).
// - Single item (finished subagent or running command): 1-line direct-click crown, no corner badge,
//   clicking navigates directly to the subagent or background command.
// - Multi-item header: separate monochrome 9+ icon sub-badges for subagents and commands side by side
//   on the left with no divider; command badge is non-clickable (header click toggles open/closed).
// - Steady hide and panel utility icons on the right; no shell group-hover fade.
// - Open list: flat direct-click rows with no divider, no working details, and no inline expansion.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom, trackReactScheduler } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
  cmuxExperiments: {},
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

trackReactScheduler();
const { act, createElement } = await import("react");
const { createRoot } = await import("react-dom/client");
const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
const { trayItems, finishedTrayItems } = await import("../src/agent-session/acpmux/subagents/runningTray");
const { SubagentTray } = await import("../src/agent-session/acpmux/subagents/SubagentTray");
const { resetTrayOpenMemory } = await import("../src/agent-session/acpmux/subagents/trayFoldMemory");
type Subagent = import("../src/agent-session/acpmux/subagents/subagentFold").Subagent;
type BackgroundCommand = import("../src/agent-session/acpmux/session-info/processes").BackgroundCommand;

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});
setPaneLanguage("en");

const now = Date.now();
const makeAgent = (id: string, task: string, overrides: Partial<Subagent> = {}): Subagent => ({
  id,
  parent: null,
  name: id,
  task,
  state: "running",
  action: "Bash",
  background: true,
  startedAt: now - 45_000,
  harness: "claude",
  ...overrides,
});

const makeCommand = (id: string, command: string, overrides: Partial<BackgroundCommand> = {}): BackgroundCommand => ({
  id,
  command,
  processId: id,
  toolCallId: `call-${id}`,
  state: "running",
  startedAt: now - 20_000,
  ...overrides,
});

async function mount(props: Record<string, unknown>) {
  scope.cmuxExperiments = {};
  resetTrayOpenMemory();
  const host = dom.window.document.getElementById("root")!;
  const root = createRoot(host);
  await act(async () =>
    root.render(
      createElement(SubagentTray, {
        items: [],
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
        ...props,
      }),
    ),
  );
  return {
    host,
    tray: () => host.querySelector<HTMLElement>(".acpmux-running-tray")!,
    head: () => host.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!,
    done: async () => act(async () => root.unmount()),
  };
}

describe("Leading Pair composer crown", () => {
  test("single finished subagent renders a direct-click minimal crown with no badge and opens directly", async () => {
    const opened: string[] = [];
    const doneAgent = makeAgent("a1", "Improve todo.html", {
      state: "completed",
      endedAt: now - 1_000,
    });
    const { host, tray, head, done } = await mount({
      items: [],
      finished: finishedTrayItems([doneAgent], []),
      onOpen: (id: string) => opened.push(id),
      onTuck: () => {},
      onOpenPanel: () => {},
    });
    try {
      expect(tray().hasAttribute("data-crown")).toBe(true);
      expect(tray().classList.contains("ui-glass")).toBe(false);
      expect(host.querySelector(".acpmux-crown__sub-badge")).toBeNull();
      expect(host.querySelector(".acpmux-crown__chev")).toBeNull();
      expect(head().textContent).toContain("Improve todo.html");
      expect(host.querySelector(".acpmux-crown__state-word")?.textContent).toBe("Done");
      await act(async () => head().click());
      expect(opened).toEqual(["a1"]);
      expect(host.querySelector(".acpmux-running-tray__list")).toBeNull();
    } finally {
      await done();
    }
  });

  test("single running command navigates directly to the background command on click", async () => {
    const openedCmds: string[] = [];
    const cmd = makeCommand("c1", "bun test webviews/subagents", { description: "Run subagent tests" });
    const { host, head, done } = await mount({
      items: trayItems([], [cmd], [], true),
      onOpenCommand: (entry: BackgroundCommand) => openedCmds.push(entry.id),
      canOpenTerminal: false,
      canReadTail: true,
    });
    try {
      expect(host.querySelector(".acpmux-crown__sub-badge")).toBeNull();
      expect(head().textContent).toContain("Run subagent tests");
      await act(async () => head().click());
      expect(openedCmds).toEqual(["c1"]);
      expect(host.querySelector(".acpmux-running-tray__tail")).toBeNull();
    } finally {
      await done();
    }
  });

  test("multi-item header shows separate leading pair sub-badges with 9+ cap, non-clickable command badge, and no divider", async () => {
    const agents = Array.from({ length: 12 }, (_, idx) =>
      makeAgent(`a${idx}`, `Subagent task ${idx}`, {
        harness: idx % 2 === 0 ? "claude" : "codex",
        startedAt: now - (60 - idx) * 1000,
      }),
    );
    const cmds = [makeCommand("c1", "bun test"), makeCommand("c2", "cargo test")];
    const openedCmds: string[] = [];
    let tucked = 0;
    let panelOpened = 0;
    const { host, head, done } = await mount({
      items: trayItems(agents, cmds, [], true),
      onOpenCommand: (entry: BackgroundCommand) => openedCmds.push(entry.id),
      onTuck: () => {
        tucked += 1;
      },
      onOpenPanel: () => {
        panelOpened += 1;
      },
    });
    try {
      const agentBadge = host.querySelector('[data-badge-kind="agents"] .acpmux-crown__sub-badge');
      const cmdBadge = host.querySelector('[data-badge-kind="commands"] .acpmux-crown__sub-badge');
      expect(agentBadge?.textContent).toBe("9+");
      expect(cmdBadge?.textContent).toBe("2");
      // The header keeps the semantic sentence on the opaque crown (Leo, 2026-11-27: "i want this / new
      // semantic text, but just bring back the opaque hat"), not one lead item's name.
      const title = host.querySelector(".acpmux-crown__bar .acpmux-crown__name");
      expect(title?.hasAttribute("data-line")).toBe(true);
      expect(title?.textContent).toMatch(/12 subagents working/);
      expect(title?.textContent).toMatch(/2 background commands running/);
      // Command badge is a plain span inside the header button, not a separate clickable button.
      const cmdBadgeWrap = host.querySelector<HTMLElement>('[data-badge-kind="commands"]')!;
      expect(cmdBadgeWrap.tagName).toBe("SPAN");
      expect(cmdBadgeWrap.closest("button")).toBe(head());
      // Clicking the command badge toggles the hat open rather than jumping directly to a command.
      await act(async () => cmdBadgeWrap.click());
      expect(openedCmds).toEqual([]);
      expect(head().getAttribute("aria-expanded")).toBe("true");
      // Steady hide & panel buttons work independently without toggling the hat.
      const hideBtn = host.querySelector<HTMLButtonElement>(".acpmux-running-tray__tuck")!;
      const panelBtn = host.querySelector<HTMLButtonElement>(".acpmux-running-tray__open")!;
      expect(head().contains(hideBtn)).toBe(false);
      expect(head().contains(panelBtn)).toBe(false);
      await act(async () => hideBtn.click());
      await act(async () => panelBtn.click());
      expect(tucked).toBe(1);
      expect(panelOpened).toBe(1);
      expect(head().getAttribute("aria-expanded")).toBe("true");
    } finally {
      await done();
    }
  });

  test("open list rows have no divider, no working details, no expansion, and navigate directly on click", async () => {
    const opened: string[] = [];
    const stopped: string[] = [];
    const a1 = makeAgent("a1", "Refactor composer hat tokens", { action: "Read" });
    const a2 = makeAgent("a2", "Audit keyboard focus traps", { harness: "codex" });
    const c1 = makeCommand("c1", "bun test webviews/subagents", { description: "Run subagent tests" });
    const { host, head, done } = await mount({
      items: trayItems([a1, a2], [c1], [], true),
      onOpen: (id: string) => opened.push(`agent:${id}`),
      onOpenCommand: (entry: BackgroundCommand) => opened.push(`command:${entry.id}`),
      canReadTail: true,
      canOpenTerminal: false,
      stop: async (id: string) => {
        stopped.push(`agent:${id}`);
      },
      stopProcess: async (id: string) => {
        stopped.push(`process:${id}`);
      },
    });
    try {
      await act(async () => head().click());
      const rows = [...host.querySelectorAll<HTMLElement>(".acpmux-crown__row")];
      expect(rows.length).toBe(3);
      // No working detail lines and no inline expansion tails.
      expect(host.querySelector(".acpmux-agent-line__latest, .acpmux-agent-line__latest-inline")).toBeNull();
      expect(host.querySelector(".acpmux-running-tray__tail")).toBeNull();
      // Clicking subagent and command rows navigates directly instead of expanding.
      for (const row of rows) {
        await act(async () => row.querySelector<HTMLButtonElement>(".acpmux-crown__row-btn")!.click());
      }
      expect(opened).toEqual(["agent:a1", "agent:a2", "command:c1"]);
      expect(host.querySelector(".acpmux-running-tray__tail")).toBeNull();
      // Stop buttons live in fixed state-slots as siblings of row buttons and stop without navigating.
      const stopBtn = rows[0]!.querySelector<HTMLButtonElement>(".cv-subagent__stop")!;
      expect(rows[0]!.querySelector(".acpmux-crown__row-btn")!.contains(stopBtn)).toBe(false);
      await act(async () => stopBtn.click());
      expect(stopped).toEqual(["agent:a1"]);
      expect(opened).toHaveLength(3);
    } finally {
      await done();
    }
  });

  test("a stopped resumable subagent offers Resume in the crown line's slot, and a lone running one says its state", async () => {
    const resumed: string[] = [];
    const stoppedAgent = makeAgent("s1", "Rebuild the icon atlas", {
      state: "cancelled",
      resumable: true,
      harness: undefined,
      endedAt: now - 5_000,
    });
    const running = makeAgent("r1", "Audit keyboard focus traps");
    const { host, head, done } = await mount({
      items: trayItems([running], [], [], true),
      finished: finishedTrayItems([stoppedAgent], []),
      resume: {
        resumeAgent: async (agent: Subagent) => {
          resumed.push(agent.id);
          return undefined;
        },
      },
    });
    try {
      await act(async () => head().click());
      const row = [...host.querySelectorAll<HTMLElement>(".acpmux-crown__row")].find((el) =>
        el.textContent?.includes("Rebuild the icon atlas"),
      )!;
      expect(row.hasAttribute("data-stoppable")).toBe(true);
      const resumeBtn = row.querySelector<HTMLButtonElement>(".acpmux-crown__stop-wrap .cv-subagent-resume")!;
      expect(resumeBtn).not.toBeNull();
      expect(row.querySelector(".acpmux-crown__row-btn")!.contains(resumeBtn)).toBe(false);
      await act(async () => resumeBtn.click());
      expect(resumed).toEqual(["s1"]);
    } finally {
      await done();
    }
    const lone = await mount({ items: trayItems([running], [], [], true) });
    try {
      const sr = lone.head().querySelector(".acpmux-agent-line__sr");
      expect(sr?.textContent?.length ?? 0).toBeGreaterThan(0);
    } finally {
      await lone.done();
    }
  });

  test("a header toggle rests the whole crown's hover until the pointer really moves", async () => {
    const a1 = makeAgent("a1", "Refactor composer hat tokens");
    const a2 = makeAgent("a2", "Audit keyboard focus traps");
    const { tray, head, done } = await mount({ items: trayItems([a1, a2], [], [], true) });
    const pointer = (type: string, x: number, y: number) =>
      new dom.window.MouseEvent(type, { bubbles: true, clientX: x, clientY: y, detail: 1 });
    try {
      expect(tray().hasAttribute("data-hover-quiet")).toBe(false);
      await act(async () => head().dispatchEvent(pointer("click", 40, 20)));
      // Open: the bar and the line that lands under the still pointer stay unlit.
      expect(tray().hasAttribute("data-hover-quiet")).toBe(true);
      expect(tray().querySelectorAll(".acpmux-crown__row").length).toBe(2);
      // A move event at the same point (layout moving under the pointer) keeps the rest.
      await act(async () => tray().dispatchEvent(pointer("pointermove", 40, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(true);
      // A sub-2px move (a fractional pointer under page zoom) keeps it too.
      await act(async () => tray().dispatchEvent(pointer("pointermove", 41, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(true);
      // A real move ends it, and hover tints come back.
      await act(async () => tray().dispatchEvent(pointer("pointermove", 44, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(false);
      // A keyboard toggle (detail 0, no point): the first move only anchors, the next real move ends it.
      await act(async () => head().dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 0 })));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(true);
      await act(async () => tray().dispatchEvent(pointer("pointermove", 80, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(true);
      await act(async () => tray().dispatchEvent(pointer("pointermove", 90, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(false);
      // A press ends it at once (a right-click right after a toggle shows the line's Stop).
      await act(async () => head().dispatchEvent(pointer("click", 90, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(true);
      await act(async () => tray().dispatchEvent(pointer("pointerdown", 90, 20)));
      expect(tray().hasAttribute("data-hover-quiet")).toBe(false);
    } finally {
      await done();
    }
  });

  test("preserves head button identity on 1 -> 2 transition, renders fallback mark for unknown harness, and distinguishes waiting/failed/stopped states", async () => {
    scope.cmuxExperiments = {};
    resetTrayOpenMemory();
    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    const a1 = makeAgent("a1", "Unknown harness run", { harness: undefined });
    const a2 = makeAgent("a2", "Waiting review", { harness: "codex" });
    const aFailed = makeAgent("a3", "Failed check", { state: "failed", endedAt: now - 1_000 });
    const aStopped = makeAgent("a4", "Stopped check", { state: "cancelled", endedAt: now - 1_000 });
    try {
      await act(async () =>
        root.render(
          createElement(SubagentTray, {
            items: trayItems([a1], [], [], true),
            working: true,
            waiting: new Set<string>(),
            onOpen: () => {},
          }),
        ),
      );
      const firstBtn = host.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      // Unknown harness still renders a fallback icon glyph (never blank space).
      expect(host.querySelector('[data-agent-mark="unknown"]')).toBeNull();
      expect(host.querySelector(".acpmux-crown__icon-glyph svg")).not.toBeNull();

      await act(async () =>
        root.render(
          createElement(SubagentTray, {
            items: trayItems([a1, a2], [], [], true),
            finished: finishedTrayItems([aFailed, aStopped], []),
            working: true,
            waiting: new Set<string>(["a2"]),
            onOpen: () => {},
          }),
        ),
      );
      // Same button node stays mounted across 1 -> multi transition.
      expect(host.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")).toBe(firstBtn);
      // Multi-item header prioritizes waiting state when a subagent awaits input.
      expect(host.querySelector(".acpmux-crown__bar")?.getAttribute("data-status")).toBe("waiting");

      // Open list surfaces waiting/failed/stopped words without dimming waiting or failed rows.
      await act(async () => firstBtn.click());
      const rows = [...host.querySelectorAll<HTMLElement>(".acpmux-crown__row")];
      const byStatus = (s: string) => rows.find((r) => r.getAttribute("data-status") === s);
      expect(byStatus("waiting")?.hasAttribute("data-done")).toBe(false);
      expect(byStatus("failed")?.hasAttribute("data-done")).toBe(false);
      expect(byStatus("stopped")?.hasAttribute("data-done")).toBe(true);
      expect(byStatus("failed")?.querySelector(".acpmux-crown__state-word")?.textContent).toBe("Failed");
      expect(byStatus("stopped")?.querySelector(".acpmux-crown__state-word")?.textContent).toBe("Cancelled");

      // Escape folds the open crown list back to the header.
      await act(async () => {
        host
          .querySelector(".acpmux-running-tray")!
          .dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      });
      expect(firstBtn.getAttribute("aria-expanded")).toBe("false");
    } finally {
      await act(async () => root.unmount());
    }
  });
  test("the summary bar never draws the done check while the chat's own turn still runs (cmux#85070)", async () => {
    // The person's bar read "1 subagent finished, 5 subagents stopped" with the done check while the
    // main agent was still working: every subagent had ended, so the bar read the whole run as over.
    const ended = [
      makeAgent("done", "Review the diff", { state: "completed", endedAt: now - 5_000 }),
      ...Array.from({ length: 5 }, (_, idx) =>
        makeAgent(`cut${idx}`, `Audit part ${idx}`, {
          state: idx % 2 === 0 ? "disconnected" : "cancelled",
          endedAt: now - 4_000 + idx,
        }),
      ),
    ];
    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    const render = (working: boolean) =>
      act(async () =>
        root.render(
          createElement(SubagentTray, {
            items: trayItems(ended, [], [], working),
            finished: finishedTrayItems(ended, []),
            working,
            waiting: new Set<string>(),
            onOpen: () => {},
          }),
        ),
      );
    scope.cmuxExperiments = {};
    resetTrayOpenMemory();
    try {
      await render(true);
      const bar = () => host.querySelector<HTMLElement>(".acpmux-crown__bar")!;
      expect(bar().querySelector(".acpmux-crown__name")?.textContent).toBe("1 subagent finished, 5 subagents stopped");
      // The turn runs: the bar says so, never done.
      expect(bar().querySelector("[data-done-check]")).toBeNull();
      expect(bar().hasAttribute("data-done")).toBe(false);
      expect(bar().getAttribute("data-status")).toBe("running");

      // The turn ended: the bar marks itself done without drawing a redundant single top-level checkmark beside the tools divider.
      await render(false);
      expect(bar().querySelector("[data-done-check]")).toBeNull();
      expect(bar().hasAttribute("data-done")).toBe(true);
      expect(bar().getAttribute("data-status")).toBe("done");
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("all-done multi-item hat omits the single top-level checkmark while keeping per-row checkmarks", async () => {
    const doneAgents = [
      makeAgent("a1", "Check tests", { state: "completed", startedAt: now - 54_000, endedAt: now }),
      makeAgent("a2", "Audit layout", { state: "completed", startedAt: now - 292_000, endedAt: now }),
      makeAgent("a3", "Verify icons", { state: "completed", startedAt: now - 37_000, endedAt: now }),
    ];
    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    scope.cmuxExperiments = {};
    resetTrayOpenMemory();
    try {
      await act(async () =>
        root.render(
          createElement(SubagentTray, {
            items: trayItems(doneAgents, [], [], false),
            finished: finishedTrayItems(doneAgents, []),
            working: false,
            waiting: new Set<string>(),
            onOpen: () => {},
          }),
        ),
      );
      const bar = host.querySelector<HTMLElement>(".acpmux-crown__bar")!;
      expect(bar.getAttribute("data-status")).toBe("done");
      expect(bar.querySelector("[data-done-check]")).toBeNull();
      // Expand the hat and verify each finished row still shows its own checkmark.
      await act(async () => bar.querySelector<HTMLButtonElement>(".acpmux-crown__head-btn")!.click());
      const rows = [...host.querySelectorAll<HTMLElement>(".acpmux-crown__row")];
      expect(rows.length).toBe(3);
      for (const row of rows) expect(row.querySelector("[data-done-check]")).not.toBeNull();
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("crown bar trailing controls and divider align with the composer action column tokens", async () => {
    const fs = await import("node:fs");
    const path = await import("node:path");
    const css = fs.readFileSync(
      path.resolve(import.meta.dir, "../src/agent-session/acpmux/subagents/crownHat.css"),
      "utf8",
    );
    const rule = (selector: string): string => {
      const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
      const match = css.match(new RegExp(`${escaped}\\s*\\{([^}]*)\\}`));
      if (!match) throw new Error(`missing CSS rule for ${selector}`);
      return match[1]!;
    };
    // Header bar, tools group, and open rows share --acpmux-tray-gap (= --acpmux-composer-action-gap).
    expect(rule(".acpmux-crown__bar")).toContain("gap: var(--acpmux-tray-gap)");
    expect(rule(".acpmux-crown__tools")).toContain("gap: var(--acpmux-tray-gap)");
    expect(rule(".acpmux-crown__row")).toContain("gap: var(--acpmux-tray-gap)");
    // State slot, utility tools, chevron, and row nav arrow share --acpmux-tray-control (= --acpmux-composer-control)
    // so the rightmost crown icons center directly over Stop and the mic below at every density.
    expect(rule(".acpmux-crown__state-slot")).toContain("width: var(--acpmux-tray-control)");
    expect(rule(".acpmux-running-tray[data-crown] .acpmux-crown__tool")).toContain("width: var(--acpmux-tray-control)");
    expect(
      rule(
        ".acpmux-running-tray[data-crown] .acpmux-running-tray__tuck,\n.acpmux-running-tray[data-crown] .acpmux-running-tray__open",
      ),
    ).toContain("width: var(--acpmux-tray-control)");
    expect(rule(".acpmux-crown__chev")).toContain("width: var(--acpmux-tray-control)");
    expect(rule(".acpmux-crown__nav-arrow")).toContain("width: var(--acpmux-tray-control)");
    // Symmetric divider margin with equal bar/tools gaps puts the hairline dead-center between status and Hide.
    expect(rule(".acpmux-crown__vdiv")).toContain("margin-inline: 0");
  });

  test("chat composer footer does not render the machine chip", async () => {
    const fs = await import("node:fs");
    const path = await import("node:path");
    const composer = fs.readFileSync(path.resolve(import.meta.dir, "../src/agent-session/acpmux/Composer.tsx"), "utf8");
    expect(composer).not.toContain("MachineChip");
    expect(composer).not.toContain("acpmux-machine-chip-slot");
  });
});
