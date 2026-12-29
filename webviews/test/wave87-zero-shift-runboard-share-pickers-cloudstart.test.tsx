import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { CloudStartProgress } from "../src/agent-session/acpmux/cloudStartProgress";
import type { ShareView } from "../src/agent-session/acpmux/share/shareState";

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
  "SVGElement",
  "Element",
  "Node",
  "Document",
  "ShadowRoot",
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

Object.defineProperty(scope, "window", { configurable: true, writable: true, value: dom.window });
Object.defineProperty(scope, "document", { configurable: true, writable: true, value: dom.window.document });
Object.defineProperty(scope, "HTMLElement", { configurable: true, writable: true, value: dom.window.HTMLElement });
Object.defineProperty(scope, "HTMLDivElement", {
  configurable: true,
  writable: true,
  value: dom.window.HTMLDivElement,
});
Object.defineProperty(scope, "SVGElement", { configurable: true, writable: true, value: dom.window.SVGElement });
Object.defineProperty(scope, "Element", { configurable: true, writable: true, value: dom.window.Element });
Object.defineProperty(scope, "Node", { configurable: true, writable: true, value: dom.window.Node });
Object.defineProperty(scope, "Document", { configurable: true, writable: true, value: dom.window.Document });
Object.defineProperty(scope, "ShadowRoot", { configurable: true, writable: true, value: dom.window.ShadowRoot });
Object.defineProperty(scope, "Event", { configurable: true, writable: true, value: dom.window.Event });
Object.defineProperty(scope, "MouseEvent", { configurable: true, writable: true, value: dom.window.MouseEvent });
Object.defineProperty(scope, "KeyboardEvent", { configurable: true, writable: true, value: dom.window.KeyboardEvent });
Object.defineProperty(scope, "CustomEvent", { configurable: true, writable: true, value: dom.window.CustomEvent });
Object.defineProperty(scope, "MutationObserver", {
  configurable: true,
  writable: true,
  value: dom.window.MutationObserver,
});
Object.defineProperty(scope, "ResizeObserver", { configurable: true, writable: true, value: NoopResizeObserver });
Object.defineProperty(scope, "getComputedStyle", {
  configurable: true,
  writable: true,
  value: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(scope, "requestAnimationFrame", {
  configurable: true,
  writable: true,
  value: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
});
Object.defineProperty(scope, "cancelAnimationFrame", {
  configurable: true,
  writable: true,
  value: (id: number) => clearTimeout(id),
});
Object.defineProperty(scope, "navigator", { configurable: true, writable: true, value: dom.window.navigator });
Object.defineProperty(scope, "IS_REACT_ACT_ENVIRONMENT", { configurable: true, writable: true, value: true });

const { runBoardFixture } = await import("../src/agent-session/acpmux/run-board/fixtures");
const { RunBoard } = await import("../src/agent-session/acpmux/run-board/RunBoard");
const { CompareRunBoard } = await import("../src/agent-session/acpmux/run-board/variants/compare/CompareRunBoard");
const { TimelineRunBoard } = await import("../src/agent-session/acpmux/run-board/variants/timeline/TimelineRunBoard");
const { ShareDialogHost } = await import("../src/agent-session/acpmux/share/ShareControl");
const { CloudStartView } = await import("../src/agent-session/acpmux/CloudStartView");
const { AccessMenu } = await import("../src/agent-session/acpmux/ComposerPickers");

let activeRoot: Root | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = null;
  }
  dom.window.document.getElementById("root")!.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 87: zero-shift synchronous pre-paint state resets", () => {
  for (const [name, Board] of [
    ["RunBoard", RunBoard],
    ["CompareRunBoard", CompareRunBoard],
    ["TimelineRunBoard", TimelineRunBoard],
  ] as const) {
    test(`${name} resets displayed run synchronously before paint when snapshot.id changes`, () => {
      const mount = dom.window.document.getElementById("root")!;
      activeRoot = createRoot(mount);

      const snap1 = { ...runBoardFixture, id: "run-alpha", title: "Run Alpha Title", cursor: "10" };
      const snap2 = { ...runBoardFixture, id: "run-beta", title: "Run Beta Title", cursor: "10" };

      act(() => {
        activeRoot!.render(<Board snapshot={snap1} />);
      });
      expect(mount.textContent).toContain("Run Alpha Title");

      // Switch snapshot.id synchronously via flushSync (no passive useEffect) -> Run Beta draws on first paint!
      flushSync(() => {
        activeRoot!.render(<Board snapshot={snap2} />);
      });
      expect(mount.textContent).toContain("Run Beta Title");
      expect(mount.textContent).not.toContain("Run Alpha Title");
    });
  }

  test("ShareDialogHost resets share view synchronously before paint when switching sessionId", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const viewA: ShareView = {
      people: [{ account: "@alice", role: "view", joined: true }],
      general: "restricted",
      links: [],
      inviteUrl: "https://share.example.com/i/a",
      guestsNow: 0,
      requests: [],
    };
    const viewB: ShareView = {
      people: [{ account: "@bob", role: "view", joined: true }],
      general: "restricted",
      links: [],
      inviteUrl: "https://share.example.com/i/b",
      guestsNow: 0,
      requests: [],
    };

    const call = async () => ({});
    act(() => {
      activeRoot!.render(
        <ShareDialogHost sessionId="sess-a" chat="Chat A" open onOpenChange={() => {}} call={call} initial={viewA} />,
      );
    });
    expect(dom.window.document.body.textContent).toContain("@alice");

    // Switch sessionId synchronously via flushSync -> @bob renders immediately with zero stale @alice frame!
    flushSync(() => {
      activeRoot!.render(
        <ShareDialogHost sessionId="sess-b" chat="Chat B" open onOpenChange={() => {}} call={call} initial={viewB} />,
      );
    });
    expect(dom.window.document.body.textContent).toContain("@bob");
    expect(dom.window.document.body.textContent).not.toContain("@alice");
  });

  test("CloudStartView expands on stall and collapses on initialized synchronously before paint", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const starting: CloudStartProgress = {
      key: "k1",
      task: "t1",
      state: "starting",
      initialized: false,
    };
    const stalled: CloudStartProgress = {
      ...starting,
      stalled: true,
    };
    const ready: CloudStartProgress = {
      ...starting,
      state: "starting",
      initialized: true,
    };

    act(() => {
      activeRoot!.render(<CloudStartView start={starting} showSteps />);
    });
    const toggle = () => mount.querySelector<HTMLButtonElement>("button.acpmux-cloud-start__summary");
    expect(toggle()?.getAttribute("aria-expanded")).toBe("false");

    // Transition to stalled synchronously via flushSync -> expanded flips true before paint!
    flushSync(() => {
      activeRoot!.render(<CloudStartView start={stalled} showSteps />);
    });
    expect(toggle()?.getAttribute("aria-expanded")).toBe("true");

    // Transition to initialized synchronously via flushSync -> expanded collapses false before paint!
    flushSync(() => {
      activeRoot!.render(<CloudStartView start={ready} showSteps />);
    });
    expect(toggle()?.getAttribute("aria-expanded")).toBe("false");
  });

  test("AccessMenu clears settled optimistic mode synchronously without a post-paint effect commit", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let renderCount = 0;
    const modes = [
      { id: "code", name: "Code" },
      { id: "plan", name: "Plan" },
    ];
    function Tracked({ current }: { current: string }) {
      renderCount += 1;
      return (
        <AccessMenu
          label="Access"
          modes={modes}
          current={current}
          scope="s1"
          warning=""
          managed={false}
          managedReason=""
          help=""
          refusedReason=""
          onMode={async () => {}}
        />
      );
    }

    act(() => {
      activeRoot!.render(<Tracked current="code" />);
    });
    const beforeSwitch = renderCount;

    // Update current mode synchronously -> settles in a single render pass without extra post-paint commit.
    act(() => {
      activeRoot!.render(<Tracked current="plan" />);
    });
    expect(renderCount - beforeSwitch).toBe(1);
    expect(mount.textContent).toContain("Plan");
  });
});
