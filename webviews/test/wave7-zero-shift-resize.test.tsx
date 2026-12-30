import { afterEach, describe, expect, test } from "bun:test";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { AgentQuestion } from "../src/agent-session/acpmux/question/model";
import { settleReact } from "./support/domTeardown";

const QUESTION_FIXTURE = fileURLToPath(
  new URL(
    "../../Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/pending-with-preview.json",
    import.meta.url,
  ),
);

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

const GLOBALS = [
  "window",
  "document",
  "navigator",
  "localStorage",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "DOMParser",
  "ResizeObserver",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

let roCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }> = [];
let roInstances = 0;

class MockMutationObserver implements MutationObserver {
  observe() {}
  disconnect() {}
  takeRecords(): MutationRecord[] {
    return [];
  }
}

function triggerResizeBatch(targets: Element[]) {
  for (const entry of roCallbacks) {
    const matched = targets.filter((t) => entry.targets.has(t));
    if (matched.length === 0) continue;
    entry.cb(
      matched.map(
        (target) =>
          ({
            target,
            contentRect: target.getBoundingClientRect(),
            borderBoxSize: [],
            contentBoxSize: [],
            devicePixelContentBoxSize: [],
          }) as unknown as ResizeObserverEntry,
      ),
      {} as ResizeObserver,
    );
  }
}

function installDom(): HTMLElement {
  roCallbacks = [];
  roInstances = 0;
  // Fresh constructor per test so sharedResizeObserver's WeakMap<ctor, Pool> isolates each test cleanly.
  class TestResizeObserver implements ResizeObserver {
    private readonly record: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      roInstances += 1;
      this.record = { cb, targets: new Set() };
      roCallbacks.push(this.record);
    }
    observe(target: Element) {
      this.record.targets.add(target);
    }
    unobserve(target: Element) {
      this.record.targets.delete(target);
    }
    disconnect() {
      this.record.targets.clear();
    }
  }
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    DOMParser: dom.window.DOMParser,
    ResizeObserver: TestResizeObserver,
    MutationObserver: MockMutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function defineBox(
  el: HTMLElement,
  dims: {
    width?: () => number;
    height?: () => number;
    scrollHeight?: () => number;
  },
) {
  if (dims.width) {
    Object.defineProperty(el, "clientWidth", { configurable: true, get: dims.width });
    Object.defineProperty(el, "offsetWidth", { configurable: true, get: dims.width });
  }
  if (dims.height) {
    Object.defineProperty(el, "clientHeight", { configurable: true, get: dims.height });
    Object.defineProperty(el, "offsetHeight", { configurable: true, get: dims.height });
  }
  if (dims.scrollHeight) {
    Object.defineProperty(el, "scrollHeight", { configurable: true, get: dims.scrollHeight });
  }
  el.getBoundingClientRect = () =>
    ({
      x: 0,
      y: 0,
      left: 0,
      top: 0,
      width: dims.width?.() ?? 0,
      height: dims.height?.() ?? 0,
      right: dims.width?.() ?? 0,
      bottom: dims.height?.() ?? 0,
      toJSON: () => ({}),
    }) as DOMRect;
}

describe("Wave 7 zero-shift resize & two-phase sharedResizeObserver", () => {
  test("FramesDock ignores 0x0 hidden-tab resize deliveries without clamping saved coordinates and commits resize synchronously in Phase 2", async () => {
    const mount = installDom();
    const { setChatDisplay, resetChatDisplayForTests, FRAMES_PREVIEW_KEY } =
      await import("../src/agent-session/acpmux/chatDisplay");
    const { saveDock } = await import("../src/agent-session/acpmux/liveFrames/dockState");
    const { FramesDock } = await import("../src/agent-session/acpmux/liveFrames/FramesDock");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    setChatDisplay({ [FRAMES_PREVIEW_KEY]: true });
    try {
      saveDock("pane-w7", { x: 820, y: 500, width: 300, height: 225, mode: "open" });

      let paneW = 1200;
      let paneH = 800;
      const latest = async () => ({
        seq: 1,
        frame: { seq: 1, url: "data:image/png;base64,AA==", turn: 1, mime: "image/png" } as any,
      });

      // Return visible pane dimensions on mount before the first frame arrives.
      const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
      dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
        if (this.classList.contains("acpmux-frames-dock-layer")) {
          return {
            x: 0,
            y: 0,
            left: 0,
            top: 0,
            width: paneW,
            height: paneH,
            right: paneW,
            bottom: paneH,
            toJSON: () => ({}),
          } as DOMRect;
        }
        return origRect.call(this);
      };

      try {
        root = createRoot(mount);
        await act(async () => {
          root!.render(<FramesDock pane="pane-w7" latest={latest} working={false} />);
        });
        await settleReact();

        const layer = mount.querySelector<HTMLElement>(".acpmux-frames-dock-layer")!;
        const dockEl = mount.querySelector<HTMLElement>(".acpmux-frames-dock")!;
        expect(layer).not.toBeNull();
        expect(dockEl).not.toBeNull();
        expect(dockEl.style.transform).toBe("translate(820px, 500px)");

        // Hide tab (0x0): dock MUST NOT clamp x/y down to fallback 600x400 (300px, 175px).
        paneW = 0;
        paneH = 0;
        await act(async () => {
          triggerResizeBatch([layer]);
        });
        expect(dockEl.style.transform).toBe("translate(820px, 500px)");

        // Shrink visibly to 700x600: sibling Phase-1 observer must see old transform,
        // and Phase 2 must synchronously commit translate(400px, 375px) before returning.
        const probe = document.createElement("div");
        mount.appendChild(probe);
        let transformInPhase1: string | undefined;
        let transformSyncAfter: string | undefined;
        const stopProbe = observeElementResize(probe, () => {
          transformInPhase1 = dockEl.style.transform;
        });
        paneW = 700;
        paneH = 600;
        await act(async () => {
          triggerResizeBatch([layer, probe]);
          transformSyncAfter = dockEl.style.transform;
        });
        stopProbe();
        expect(transformInPhase1).toBe("translate(820px, 500px)");
        expect(transformSyncAfter).toBe("translate(400px, 375px)");
      } finally {
        dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
      }
    } finally {
      resetChatDisplayForTests();
    }
  });

  test("EnvQuickSection uses shared observeElementResize and commits slot count synchronously in Phase 2 without a raw ResizeObserver", async () => {
    const mount = installDom();
    const { UiProvider } = await import("../src/ui/UiProvider");
    const { EnvQuickSection } = await import("../src/agent-session/acpmux/cloudOptions/EnvQuickSection");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const env = {
      id: "env_w7",
      scope: "personal" as const,
      name: "Default",
      is_default: true,
      setup_script: null,
      env_vars: [{ name: "FOO", value: "1" }],
      secrets: [],
      network: { mode: "full" as const, package_managers: true, domains: [] },
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
      updated_by: "u1",
    };

    const call = async (method: string) => {
      if (method === "cloud.environment.list") return [env];
      return {};
    };

    // Prime sharedResizeObserver so we can verify EnvQuickSection does not allocate a separate ResizeObserver.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let rowCountInPhase1: number | undefined;
    const stopProbe = observeElementResize(probe, () => {
      rowCountInPhase1 = mount.querySelectorAll("ul li").length;
    });
    const observersBeforeMount = roInstances;

    let listH = 120;
    root = createRoot(mount);
    await act(async () => {
      root!.render(
        <UiProvider container={mount}>
          <EnvQuickSection value={{ environment: "env_w7" }} onChange={() => {}} call={call} />
        </UiProvider>,
      );
    });
    await settleReact();

    // Must share the singleton ResizeObserver rather than creating a raw ResizeObserver.
    expect(roInstances).toBe(observersBeforeMount);

    const listEl = mount.querySelector<HTMLUListElement>("ul")!;
    expect(listEl).not.toBeNull();
    defineBox(listEl, { height: () => listH });

    await act(async () => {
      triggerResizeBatch([listEl]);
    });
    expect(listEl.querySelectorAll("li").length).toBe(3);

    // Grow container: sibling Phase-1 observer sees 3 rows, and Phase 2 commits 9 rows synchronously.
    listH = 310;
    let countSyncAfter: number | undefined;
    await act(async () => {
      triggerResizeBatch([listEl, probe]);
      countSyncAfter = listEl.querySelectorAll("li").length;
    });
    stopProbe();
    expect(rowCountInPhase1).toBe(3);
    expect(countSyncAfter).toBe(9);
  });

  test("SlashMenu commits virtualized viewport resize updates synchronously in Phase 2", async () => {
    const mount = installDom();
    const { SlashMenu } = await import("../src/agent-session/acpmux/SlashMenu");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const matches = Array.from({ length: 60 }, (_, i) => ({
      command: { name: `cmd-${i}`, description: `desc ${i}`, source: "agent" as const },
      ranges: [] as [number, number][],
    }));

    root = createRoot(mount);
    await act(async () => {
      root!.render(<SlashMenu matches={matches} active={0} empty="empty" onHover={() => {}} onPick={() => {}} />);
    });

    const listEl = mount.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(listEl).not.toBeNull();
    let listH = 260;
    defineBox(listEl, { height: () => listH });

    await act(async () => {
      triggerResizeBatch([listEl]);
    });
    const wideCount = mount.querySelectorAll(".acpmux-slash-row").length;

    const probe = document.createElement("div");
    mount.appendChild(probe);
    let countInPhase1: number | undefined;
    let countSyncAfter: number | undefined;
    const stopProbe = observeElementResize(probe, () => {
      countInPhase1 = mount.querySelectorAll(".acpmux-slash-row").length;
    });

    listH = 64;
    await act(async () => {
      triggerResizeBatch([listEl, probe]);
      countSyncAfter = mount.querySelectorAll(".acpmux-slash-row").length;
    });
    stopProbe();

    expect(countInPhase1).toBe(wideCount);
    expect(countSyncAfter).toBeLessThan(wideCount);
  });

  test("WorkflowTasks OutputPreview ignores 0-height hidden resize and commits overflow state synchronously in Phase 2", async () => {
    const mount = installDom();
    const { WorkflowTasks } = await import("../src/agent-session/acpmux/session-info/WorkflowTasks");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const makeWorkflows = (result: string) => [
      {
        id: "wf-1",
        name: "Build",
        state: "completed" as const,
        startedAt: 1,
        endedAt: 2,
        phases: [],
        agents: [
          {
            id: "ag-1",
            name: "Worker",
            state: "completed" as const,
            result,
            startedAt: 1,
            endedAt: 2,
          },
        ],
      },
    ];

    root = createRoot(mount);
    await act(async () => {
      root!.render(
        <WorkflowTasks
          workflows={makeWorkflows("line 1\nline 2\nline 3") as any}
          onStop={async () => {}}
          onStopCommand={async () => {}}
        />,
      );
    });

    // Expand disclosures to reveal OutputPreview.
    for (let pass = 0; pass < 3; pass += 1) {
      const btn = mount.querySelector<HTMLButtonElement>('button[aria-expanded="false"]');
      if (!btn) break;
      await act(async () => {
        btn.click();
      });
    }

    const preview = mount.querySelector<HTMLElement>(".acpmux-workflow-agent__markdown")!;
    expect(preview).not.toBeNull();

    let clientH = 80;
    let scrollH = 220;
    defineBox(preview, { height: () => clientH, scrollHeight: () => scrollH });

    const probe = document.createElement("div");
    mount.appendChild(probe);
    let moreInPhase1: boolean | undefined;
    let moreSyncAfter: boolean | undefined;
    const stopProbe = observeElementResize(probe, () => {
      moreInPhase1 = preview.hasAttribute("data-more");
    });

    await act(async () => {
      triggerResizeBatch([preview, probe]);
      moreSyncAfter = preview.hasAttribute("data-more");
    });
    stopProbe();
    expect(moreInPhase1).toBe(false);
    expect(moreSyncAfter).toBe(true);

    // Hidden tab (0x0): must preserve data-more instead of flickering it off.
    clientH = 0;
    scrollH = 0;
    await act(async () => {
      triggerResizeBatch([preview]);
    });
    expect(preview.hasAttribute("data-more")).toBe(true);
  });

  test("useSessionInfo narrow-pane observer commits breakpoint changes synchronously in Phase 2", async () => {
    const mount = installDom();
    const { setHeaderState, resetHeaderStateForTests } = await import("../src/agent-session/acpmux/header/headerState");
    const { setSessionInfoOpen } = await import("../src/agent-session/acpmux/session-info/sessionInfoState");
    const { useSessionInfo } = await import("../src/agent-session/acpmux/session-info/useSessionInfo");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    setHeaderState({ inspector: true });
    setSessionInfoOpen(true);
    try {
      const shell = document.createElement("div");
      mount.appendChild(shell);
      let shellW = 0;
      defineBox(shell, { width: () => shellW, height: () => 800 });

      const snapshot = {
        sessionId: "sess-w7",
        connection: "connected",
        rows: [],
        summary: { sessionId: "sess-w7", status: "idle" },
      } as unknown as AcpmuxSnapshot;

      function Harness() {
        const info = useSessionInfo({
          snapshot,
          shell,
          grants: [],
        });
        return <div data-shown={String(info.on ? info.shown : false)} />;
      }

      root = createRoot(mount);
      await act(async () => {
        root!.render(<Harness />);
      });
      expect(mount.querySelector("[data-shown]")?.getAttribute("data-shown")).toBe("true");

      const probe = document.createElement("div");
      mount.appendChild(probe);
      let shownInPhase1: string | null | undefined;
      let shownSyncAfter: string | null | undefined;
      const stopProbe = observeElementResize(probe, () => {
        shownInPhase1 = mount.querySelector("[data-shown]")?.getAttribute("data-shown");
      });

      shellW = 480;
      await act(async () => {
        triggerResizeBatch([shell, probe]);
        shownSyncAfter = mount.querySelector("[data-shown]")?.getAttribute("data-shown");
      });
      stopProbe();

      expect(shownInPhase1).toBe("true");
      expect(shownSyncAfter).toBe("false");
    } finally {
      setSessionInfoOpen(false);
      resetHeaderStateForTests();
    }
  });

  test("ReplyMedia MediaPlayer ignores 0-height hidden video resize without flipping has-short-video ON and defers to Phase 2", async () => {
    const mount = installDom();
    const { MediaPlayer } = await import("../src/agent-session/acpmux/chips/ReplyMedia");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    root = createRoot(mount);
    await act(async () => {
      root!.render(<MediaPlayer src="blob:demo" source="demo.mp4" kind="video" name="demo.mp4" onError={() => {}} />);
    });

    const container = mount.querySelector<HTMLElement>(".cv-media.is-video")!;
    const video = container.querySelector<HTMLElement>("video")!;
    expect(container).not.toBeNull();
    expect(video).not.toBeNull();

    let videoH = 240;
    defineBox(video, { width: () => 400, height: () => videoH });
    await act(async () => {
      triggerResizeBatch([video]);
    });
    expect(container.classList.contains("has-short-video")).toBe(false);

    // Hidden tab (0-height): must NOT mark a 240px video as short (< 126px).
    videoH = 0;
    await act(async () => {
      triggerResizeBatch([video]);
    });
    expect(container.classList.contains("has-short-video")).toBe(false);

    // Actually short video (90px): sibling Phase-1 observer must see untouched class before Phase 2.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let shortInPhase1: boolean | undefined;
    const stopProbe = observeElementResize(probe, () => {
      shortInPhase1 = container.classList.contains("has-short-video");
    });

    videoH = 90;
    await act(async () => {
      triggerResizeBatch([video, probe]);
    });
    stopProbe();
    expect(shortInPhase1).toBe(false);
    expect(container.classList.contains("has-short-video")).toBe(true);
  });

  test("QuestionCard OtherRow ignores 0-width hidden resize and defers textarea height write to Phase 2", async () => {
    const mount = installDom();
    const { QuestionCard } = await import("../src/agent-session/acpmux/question/QuestionCard");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    // Disable CSS.supports('field-sizing', 'content') so the macOS 14 WebKit ResizeObserver fallback runs.
    (dom!.window as unknown as { CSS?: unknown }).CSS = { supports: () => false };

    const question: AgentQuestion = JSON.parse(fs.readFileSync(QUESTION_FIXTURE, "utf8"));

    root = createRoot(mount);
    await act(async () => {
      root!.render(<QuestionCard question={question} onReply={() => undefined} />);
    });

    const otherBtn = mount.querySelector<HTMLButtonElement>(".acpmux-question-other-choice")!;
    expect(otherBtn).not.toBeNull();
    await act(async () => {
      otherBtn.click();
    });

    const textarea = mount.querySelector<HTMLTextAreaElement>(".acpmux-question-other textarea")!;
    expect(textarea).not.toBeNull();

    let taW = 320;
    let taScrollH = 64;
    defineBox(textarea, { width: () => taW, scrollHeight: () => taScrollH });

    await act(async () => {
      triggerResizeBatch([textarea]);
    });
    expect(textarea.style.height).toBe("64px");

    // Hidden tab (0 width, 0 scrollHeight): must NOT collapse style.height to 0px.
    taW = 0;
    taScrollH = 0;
    await act(async () => {
      triggerResizeBatch([textarea]);
    });
    expect(textarea.style.height).toBe("64px");

    // Resize visibly to narrower width (200px, taller scrollHeight 96px):
    // sibling Phase-1 observer must see old 64px before Phase-2 write updates it to 96px.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let heightInPhase1: string | undefined;
    const stopProbe = observeElementResize(probe, () => {
      heightInPhase1 = textarea.style.height;
    });

    taW = 200;
    taScrollH = 96;
    await act(async () => {
      triggerResizeBatch([textarea, probe]);
    });
    stopProbe();
    expect(heightInPhase1).toBe("64px");
    expect(textarea.style.height).toBe("96px");
  });
});
