// l10n-allow-file: test fixtures and labels, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { UiProvider } from "../src/ui/UiProvider";
import { Tooltip, TooltipProvider } from "../src/ui/Tooltip";
import { ForkButton } from "../src/agent-session/acpmux/conversation/MessageActions";
import { ErrorDetails } from "../src/agent-session/acpmux/conversation/ErrorDetails";
import { ReconnectButton } from "../src/agent-session/acpmux/session-info/ConnectorsSection";
import { RunCard, type RunCardProps } from "../src/pages/home-channels/RunCard";
import { createStrings } from "../src/pages/shared/i18n";
import homeStringsTable from "../src/pages/home-channels/generated/strings.json";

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

class NoopResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

for (const [key, value] of [
  ["window", dom.window],
  ["document", dom.window.document],
  ["HTMLElement", dom.window.HTMLElement],
  ["HTMLDivElement", dom.window.HTMLDivElement],
  ["HTMLButtonElement", dom.window.HTMLButtonElement],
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
  ["requestAnimationFrame", (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number],
  ["cancelAnimationFrame", (id: number) => clearTimeout(id)],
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
  setPageHidden(false);
});

afterAll(() => {
  for (const [key, had, val] of saved) {
    if (had) Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
    else delete scope[key];
  }
  dom.window.close();
});

describe("Wave 93: zero-shift pre-paint state resets and Tooltip hidden-tab fit guard", () => {
  test("Tooltip defers fitTooltipWidth layout reads while hidden and fits once visible", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let rootWidthReads = 0;
    const origClientWidth = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientWidth");
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        if (this === dom.window.document.documentElement) rootWidthReads += 1;
        return 800;
      },
    });

    try {
      const renderTooltip = (label: string) => (
        <UiProvider container={mount}>
          <TooltipProvider>
            <Tooltip label={label}>
              <button type="button">Trigger</button>
            </Tooltip>
          </TooltipProvider>
        </UiProvider>
      );

      act(() => {
        activeRoot!.render(renderTooltip("Initial tooltip label"));
      });
      // Focus trigger so Base UI opens the tooltip popup.
      const trigger = mount.querySelector<HTMLButtonElement>("button")!;
      act(() => {
        trigger.focus();
      });

      // Hide page, update label -> fitTooltipWidth layout read must be deferred while hidden!
      setPageHidden(true);
      rootWidthReads = 0;
      act(() => {
        activeRoot!.render(renderTooltip("Updated tooltip label while hidden"));
      });
      expect(rootWidthReads).toBe(0);

      // Returning visible runs the deferred fitTooltipWidth read once.
      act(() => {
        setPageHidden(false);
      });
      expect(rootWidthReads).toBeGreaterThan(0);
    } finally {
      if (origClientWidth) Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", origClientWidth);
      else delete (dom.window.HTMLElement.prototype as { clientWidth?: number }).clientWidth;
    }
  });

  test("ForkButton resets pending state synchronously during render when throughSeq changes", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(<ForkButton throughSeq={1} onFork={() => new Promise(() => {})} />);
    });
    const btn = mount.querySelector<HTMLButtonElement>("button")!;
    act(() => {
      btn.click();
    });
    expect(btn.disabled).toBe(true);

    // Switching throughSeq via flushSync clears pending state in the same commit (zero post-paint flash).
    flushSync(() => {
      activeRoot!.render(<ForkButton throughSeq={2} onFork={() => new Promise(() => {})} />);
    });
    expect(btn.disabled).toBe(false);
  });

  test("ErrorDetails resets copied state synchronously during render when text changes", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const origClipboard = dom.window.navigator.clipboard;
    Object.defineProperty(dom.window.navigator, "clipboard", {
      configurable: true,
      value: { writeText: async () => {} },
    });

    try {
      act(() => {
        activeRoot!.render(<ErrorDetails text="error one" />);
      });
      const copyBtn = mount.querySelector<HTMLButtonElement>("button")!;
      const initialLabel = copyBtn.textContent;
      await act(async () => {
        copyBtn.click();
        await Promise.resolve();
      });
      expect(copyBtn.textContent).not.toBe(initialLabel);

      flushSync(() => {
        activeRoot!.render(<ErrorDetails text="error two" />);
      });
      expect(copyBtn.textContent).toBe(initialLabel);
    } finally {
      Object.defineProperty(dom.window.navigator, "clipboard", { configurable: true, value: origClipboard });
    }
  });

  test("ReconnectButton resets reconnecting state synchronously during render when server name changes", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(<ReconnectButton name="server-a" reconnect={() => new Promise(() => {})} />);
    });
    const btn = mount.querySelector<HTMLButtonElement>("button")!;
    act(() => {
      btn.click();
    });
    expect(btn.getAttribute("data-state")).toBe("reconnecting");

    flushSync(() => {
      activeRoot!.render(<ReconnectButton name="server-b" reconnect={() => new Promise(() => {})} />);
    });
    expect(btn.getAttribute("data-state")).toBe("idle");
  });

  test("RunCard opens synchronously during render when transitioning from completed to running", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    const strings = createStrings(homeStringsTable, ["en"]);
    const makeEntry = (status: "completed" | "running"): RunCardProps["entry"] =>
      ({
        run: {
          id: "run-1",
          conversation: "conv-1",
          author: "agent-1",
          status,
          startedAt: Date.now() - 1000,
          updatedAt: Date.now(),
          stepCount: 0,
        },
        steps: [],
        complete: true,
      }) as unknown as RunCardProps["entry"];

    act(() => {
      activeRoot!.render(
        <RunCard
          entry={makeEntry("completed")}
          author={{ id: "agent-1", name: "Chief", kind: "agent" } as never}
          strings={strings}
          onOpen={() => {}}
          onLoad={() => {}}
          live={null as never}
        />,
      );
    });
    const toggle = mount.querySelector<HTMLButtonElement>("[aria-expanded]")!;
    expect(toggle.getAttribute("aria-expanded")).toBe("false");

    // Transitioning to running expands in the same render commit (no post-paint snap).
    flushSync(() => {
      activeRoot!.render(
        <RunCard
          entry={makeEntry("running")}
          author={{ id: "agent-1", name: "Chief", kind: "agent" } as never}
          strings={strings}
          onOpen={() => {}}
          onLoad={() => {}}
          live={null as never}
        />,
      );
    });
    expect(toggle.getAttribute("aria-expanded")).toBe("true");
  });
});
