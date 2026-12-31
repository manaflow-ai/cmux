// l10n-allow-file: test fixtures and labels, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { UiProvider } from "../src/ui/UiProvider";
import { QuickModelColumns } from "../src/agent-session/acpmux/QuickModelColumns";
import type { QuickFamily } from "../src/agent-session/acpmux/quickModelMenuModel";
import { StopButton } from "../src/agent-session/acpmux/subagents/SubagentGroup";
import { EnvironmentScript } from "../src/pages/cloud/EnvironmentFields";
import type { EnvironmentState, EnvironmentStore } from "../src/pages/cloud/environmentStore";
import { AccentPicker } from "../src/pages/settings/components/AccentPicker";
import { SlackConnectionRow } from "../src/pages/settings/components/SlackAccountsCard";
import { RawRecord } from "../src/pages/terminal-history/RawRecord";
import type { TerminalHistoryStore } from "../src/pages/terminal-history/store";
import { StatusIsland } from "../src/agent-session/acpmux/statusIsland/StatusIsland";
import type { IslandState } from "../src/agent-session/acpmux/statusIsland/model";
import { createStrings } from "../src/pages/shared/i18n";
import cloudStringsTable from "../src/pages/cloud/generated/strings.json";
import historyStringsTable from "../src/pages/terminal-history/generated/strings.json";

const virtualConsole = new VirtualConsole();
virtualConsole.on("jsdomError", () => {});
const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
  virtualConsole,
});

const scope = globalThis as unknown as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "HTMLElement",
  "HTMLDivElement",
  "HTMLButtonElement",
  "HTMLInputElement",
  "HTMLDetailsElement",
  "SVGElement",
  "Element",
  "Node",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

let nextRafId = 1;
const rafQueue = new Map<number, FrameRequestCallback>();

function runNextRafFrame() {
  const pending = Array.from(rafQueue.entries());
  rafQueue.clear();
  for (const [, cb] of pending) cb(Date.now());
}

class NoopResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

const requestAnimationFrameMock = (cb: FrameRequestCallback) => {
  const id = nextRafId++;
  rafQueue.set(id, cb);
  return id;
};
const cancelAnimationFrameMock = (id: number) => {
  rafQueue.delete(id);
};

Object.defineProperty(dom.window, "requestAnimationFrame", {
  configurable: true,
  writable: true,
  value: requestAnimationFrameMock,
});
Object.defineProperty(dom.window, "cancelAnimationFrame", {
  configurable: true,
  writable: true,
  value: cancelAnimationFrameMock,
});
Object.defineProperty(dom.window, "ResizeObserver", {
  configurable: true,
  writable: true,
  value: NoopResizeObserver,
});

for (const [key, value] of [
  ["window", dom.window],
  ["document", dom.window.document],
  ["HTMLElement", dom.window.HTMLElement],
  ["HTMLDivElement", dom.window.HTMLDivElement],
  ["HTMLButtonElement", dom.window.HTMLButtonElement],
  ["HTMLInputElement", dom.window.HTMLInputElement],
  ["HTMLDetailsElement", dom.window.HTMLDetailsElement],
  ["SVGElement", dom.window.SVGElement],
  ["Element", dom.window.Element],
  ["Node", dom.window.Node],
  ["Event", dom.window.Event],
  ["MouseEvent", dom.window.MouseEvent],
  ["KeyboardEvent", dom.window.KeyboardEvent],
  ["CustomEvent", dom.window.CustomEvent],
  ["MutationObserver", dom.window.MutationObserver],
  ["ResizeObserver", NoopResizeObserver],
  ["getComputedStyle", dom.window.getComputedStyle.bind(dom.window)],
  ["requestAnimationFrame", requestAnimationFrameMock],
  ["cancelAnimationFrame", cancelAnimationFrameMock],
  ["navigator", dom.window.navigator],
  ["IS_REACT_ACT_ENVIRONMENT", true],
] as const) {
  Object.defineProperty(scope, key, { configurable: true, writable: true, value });
}

function setPageHidden(hidden: boolean) {
  const doc = dom.window.document;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  doc.dispatchEvent(new dom.window.Event("visibilitychange"));
}

let activeRoot: Root | null = null;

afterEach(async () => {
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    await act(async () => {
      r.unmount();
    });
  }
  await settleReact();
  dom.window.document.getElementById("root")!.innerHTML = "";
  rafQueue.clear();
  setPageHidden(false);
});

afterAll(() => {
  for (const [key, had, val] of saved) {
    if (had) Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
    else delete scope[key];
  }
  dom.window.close();
});

describe("Wave 91: zero-shift pre-paint resets and QuickModelColumns hidden-tab guards", () => {
  test("QuickModelColumns defers align getBoundingClientRect while hidden and returnToChip rAF cancels on hide", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const families: QuickFamily[] = [
      {
        id: "claude",
        name: "Claude",
        mark: "claude",
        accountFamily: "claude",
        models: [{ id: "claude-opus", name: "Opus", family: "claude", efforts: [] }],
        more: [],
      },
    ];

    let chipRectReads = 0;
    const origGetRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
    dom.window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.getAttribute("data-menu") === "model") chipRectReads += 1;
      return origGetRect.call(this);
    };

    function Harness() {
      const [open, setOpen] = useState(true);
      const trigger = useRef<HTMLButtonElement | null>(null);
      return (
        <UiProvider container={mount}>
          <QuickModelColumns
            open={open}
            onOpenChange={setOpen}
            trigger={trigger}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            menu={{
              models: [],
              current: "claude-opus",
              onModel() {},
              families: {
                list: families,
                current: "claude",
                onPick() {},
                onLaunch: () => true,
                stars: { has: () => false, toggle() {} },
              },
            }}
            onMore={() => {}}
          >
            Opus
          </QuickModelColumns>
        </UiProvider>
      );
    }

    try {
      setPageHidden(true);
      act(() => {
        activeRoot!.render(<Harness />);
      });
      const readsWhileHidden = chipRectReads;
      // Returning visible triggers the deferred align measurement.
      act(() => {
        setPageHidden(false);
      });
      expect(chipRectReads).toBeGreaterThan(readsWhileHidden);

      // Verify returnToChip double-rAF cancels on hide and restores focus once visible.
      const triggerBtn = mount.querySelector<HTMLButtonElement>('[data-menu="model"]')!;
      let focusCalls = 0;
      const origFocus = triggerBtn.focus.bind(triggerBtn);
      triggerBtn.focus = (opts?: FocusOptions) => {
        focusCalls += 1;
        origFocus(opts);
      };

      rafQueue.clear();
      setPageHidden(true);
      act(() => {
        dom.window.document.dispatchEvent(
          new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
        );
      });
      runNextRafFrame();
      runNextRafFrame();
      expect(focusCalls).toBe(0);

      setPageHidden(false);
      runNextRafFrame();
      runNextRafFrame();
      expect(focusCalls).toBeGreaterThanOrEqual(1);
    } finally {
      dom.window.HTMLElement.prototype.getBoundingClientRect = origGetRect;
    }
  });

  test("SubagentGroup StopButton resets stopping state synchronously during render when agent.id changes", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const makeAgent = (id: string) => ({
      id,
      parent: "parent-1",
      name: `Agent ${id}`,
      state: "running" as const,
      startedAt: 1000,
    });

    act(() => {
      activeRoot!.render(<StopButton agent={makeAgent("a1")} stop={() => new Promise(() => {})} />);
    });
    const btn = mount.querySelector<HTMLButtonElement>("button")!;
    act(() => {
      btn.click();
    });
    expect(btn.getAttribute("data-state")).toBe("stopping");

    flushSync(() => {
      activeRoot!.render(<StopButton agent={makeAgent("a2")} stop={() => new Promise(() => {})} />);
    });
    expect(btn.getAttribute("data-state")).toBe("idle");
  });

  test("EnvironmentScript resets copied state synchronously during render when script changes", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const strings = createStrings(cloudStringsTable, ["en"]);
    const makeState = (script: string): EnvironmentState =>
      ({
        draft: { script, envVars: [], ports: [], name: "env" },
        derivedScript: script,
        saving: false,
      }) as unknown as EnvironmentState;
    const store = {
      setScript: () => {},
      importScript: async () => {},
    } as unknown as EnvironmentStore;

    const origClipboard = dom.window.navigator.clipboard;
    Object.defineProperty(dom.window.navigator, "clipboard", {
      configurable: true,
      value: { writeText: async () => {} },
    });

    try {
      act(() => {
        activeRoot!.render(<EnvironmentScript state={makeState("echo 1")} store={store} strings={strings} />);
      });
      const copyBtn = mount.querySelector<HTMLButtonElement>("button.env-icon")!;
      expect(copyBtn).not.toBeNull();
      const copyLabel = copyBtn.getAttribute("aria-label");

      await act(async () => {
        copyBtn.click();
        await Promise.resolve();
      });
      expect(copyBtn.getAttribute("aria-label")).not.toBe(copyLabel);

      flushSync(() => {
        activeRoot!.render(<EnvironmentScript state={makeState("echo 2")} store={store} strings={strings} />);
      });
      expect(copyBtn.getAttribute("aria-label")).toBe(copyLabel);
    } finally {
      Object.defineProperty(dom.window.navigator, "clipboard", { configurable: true, value: origClipboard });
    }
  });

  test("AccentPicker closes synchronously during render when disabled flips true", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const choices = [
      { value: "blue", label: "Blue", swatch: "#007aff", art: false },
      { value: "green", label: "Green", swatch: "#34c759", art: false },
    ];
    act(() => {
      activeRoot!.render(
        <AccentPicker value="blue" choices={choices} labelId="lbl" label="Accent" disabled={false} onPick={() => {}} />,
      );
    });
    const btn = mount.querySelector<HTMLButtonElement>("[data-accent-picker]")!;
    act(() => {
      btn.click();
    });
    expect(btn.getAttribute("data-popup-open")).toBe("");

    flushSync(() => {
      activeRoot!.render(
        <AccentPicker value="blue" choices={choices} labelId="lbl" label="Accent" disabled={true} onPick={() => {}} />,
      );
    });
    expect(btn.getAttribute("data-popup-open")).toBeNull();
  });

  test("SlackConnectionRow clears token synchronously during render when entering awaiting phase", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const actions = {
      connect: () => {},
      disconnect: () => {},
      refresh: () => {},
      createOwnBot: () => {},
      openTokenPage: () => {},
    };
    const readyState = { phase: "ready" as const, teams: [], error: null, confirmed: true };
    const awaitingState = { phase: "awaiting" as const, teams: [], error: null, confirmed: true };

    act(() => {
      activeRoot!.render(<SlackConnectionRow state={readyState} initialOwnBot={true} {...actions} />);
    });
    const inputs = mount.querySelectorAll<HTMLInputElement>("input");
    const tokenInput = inputs[inputs.length - 1]!;
    expect(tokenInput).toBeDefined();

    const nativeSetter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
    act(() => {
      nativeSetter.call(tokenInput, "xoxe.xoxp-secret");
      tokenInput.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
    });
    expect(tokenInput.value).toBe("xoxe.xoxp-secret");

    // Transition to awaiting clears token synchronously during render (no post-paint effect needed)
    flushSync(() => {
      activeRoot!.render(<SlackConnectionRow state={awaitingState} initialOwnBot={true} {...actions} />);
    });
    flushSync(() => {
      activeRoot!.render(<SlackConnectionRow state={readyState} initialOwnBot={true} {...actions} />);
    });
    const remountedInputs = mount.querySelectorAll<HTMLInputElement>("input");
    expect(remountedInputs[remountedInputs.length - 1]!.value).toBe("");
  });

  test("RawRecord opens synchronously during render when matchOffset changes", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const strings = createStrings(historyStringsTable, ["en"]);
    const readOffsets: number[] = [];
    const store = {
      readRaw: async (_section: unknown, offset: number) => {
        readOffsets.push(offset);
        return { text: `chunk-${offset}`, nextOffset: null };
      },
    } as unknown as TerminalHistoryStore;
    const section = { start: 0, end: 1000, position: "after" as const, pageEnd: 1000 };

    act(() => {
      activeRoot!.render(<RawRecord store={store} strings={strings} section={section} matchOffset={undefined} />);
    });
    const details = mount.querySelector<HTMLDetailsElement>("details")!;
    expect(details.open).toBe(false);
    expect(readOffsets).toEqual([]);

    flushSync(() => {
      activeRoot!.render(<RawRecord store={store} strings={strings} section={section} matchOffset={420} />);
    });
    expect(details.open).toBe(true);
  });

  test("StatusIsland clears stale toggle state synchronously during render when focus changes", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const makeState = (focusId: string): IslandState => ({
      running: 1,
      waiting: 1,
      attention: {
        id: focusId,
        sessionId: `session-${focusId}`,
        permissionId: `perm-${focusId}`,
        kind: "approval",
        who: { name: `Chat ${focusId}`, chief: false },
        ask: `Run command ${focusId}`,
        detail: `echo ${focusId}`,
        answers: [
          { id: "allow", label: "Allow once", tone: "allow" },
          { id: "deny", label: "Deny", tone: "deny" },
        ],
      },
      tone: "attention",
      focus: `ask:${focusId}`,
    });
    const actions = {
      answer: async () => {},
      goTo: () => {},
      openSession: () => {},
    };

    act(() => {
      activeRoot!.render(<StatusIsland state={makeState("f1")} actions={actions} />);
    });
    const collapse = mount.querySelector<HTMLButtonElement>(".acpmux-status-island__collapse");
    expect(collapse).not.toBeNull();
    act(() => {
      collapse!.click();
    });
    expect(mount.querySelector(".acpmux-status-island__pill")).not.toBeNull();

    flushSync(() => {
      activeRoot!.render(<StatusIsland state={makeState("f2")} actions={actions} />);
    });
    expect(mount.querySelector(".acpmux-status-island__collapse")).not.toBeNull();
  });
});
