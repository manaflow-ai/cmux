// l10n-allow-file: test fixture text, not shipped UI.
import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import type { BackgroundTask } from "../src/agent-session/acpmux/backgroundTasks/backgroundTasks";
import { BackgroundTaskOutputView } from "../src/agent-session/acpmux/backgroundTasks/BackgroundTaskOutputView";
import { WorktreeSetupLine } from "../src/agent-session/acpmux/worktreeSetup";
import type { SetupView } from "../src/agent-session/acpmux/worktreeSetupModel";
import { GoBack } from "../src/pages/changelog/GoBack";
import { SCROLLING_ATTRIBUTE } from "../src/scrollers";

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function setDocumentHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, value: hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function defineScrollMetrics(
  el: HTMLElement,
  getMetrics: () => { scrollHeight: number; clientHeight: number },
  onScrollHeightRead?: () => void,
) {
  Object.defineProperty(el, "scrollHeight", {
    configurable: true,
    get() {
      onScrollHeightRead?.();
      return getMetrics().scrollHeight;
    },
  });
  Object.defineProperty(el, "clientHeight", {
    configurable: true,
    get() {
      return getMetrics().clientHeight;
    },
  });
}

describe("Wave 42: hidden-tab streaming scroll and overflow-flash guards", () => {
  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    for (const key of KEYS) saved.set(key, scope[key]);
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      Node: dom.window.Node,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      Event: dom.window.Event,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    setDocumentHidden(dom.window.document, false);
  });

  afterEach(async () => {
    if (root) {
      await act(async () => {
        root?.unmount();
      });
      root = undefined;
    }
    await settleReact();
    dom?.window.close();
    dom = undefined;
    for (const [key, value] of saved) {
      if (value === undefined) delete scope[key];
      else scope[key] = value;
    }
    saved.clear();
  });

  test("BackgroundTaskOutputView defers hidden-tab auto-scroll and catches up on visibility restore even if task finishes while hidden", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    const baseTask: BackgroundTask = {
      id: "task-1",
      toolCallId: "tc-1",
      title: "dev server",
      command: "bun run dev",
      state: "running",
      kind: "command",
    };

    await act(async () => {
      root = createRoot(container);
      root.render(<BackgroundTaskOutputView task={baseTask} readsOutput={false} />);
    });

    const scroller = container.querySelector<HTMLElement>(".acpmux-bg-output__scroll")!;
    expect(scroller).toBeTruthy();

    let reads = 0;
    let metrics = { scrollHeight: 300, clientHeight: 150 };
    defineScrollMetrics(
      scroller,
      () => metrics,
      () => {
        reads += 1;
      },
    );
    scroller.scrollTop = 0;

    setDocumentHidden(doc, true);
    reads = 0;
    metrics = { scrollHeight: 640, clientHeight: 150 };

    // Trigger running effect while hidden (no scrollHeight reads or scrollTop writes).
    await act(async () => {
      root!.render(<BackgroundTaskOutputView task={{ ...baseTask, state: "done" }} readsOutput={false} />);
    });
    await act(async () => {
      root!.render(<BackgroundTaskOutputView task={{ ...baseTask, state: "running" }} readsOutput={false} />);
    });
    expect(reads).toBe(0);
    expect(scroller.scrollTop).toBe(0);

    // Task finishes while tab is still hidden; pending scroll must survive until visible.
    await act(async () => {
      root!.render(<BackgroundTaskOutputView task={{ ...baseTask, state: "done" }} readsOutput={false} />);
    });
    expect(reads).toBe(0);
    expect(scroller.scrollTop).toBe(0);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(reads).toBeGreaterThan(0);
    expect(scroller.scrollTop).toBe(640);
  });

  test("WorktreeSetupLine defers hidden-tab log auto-scroll (including first output chunk) and catches up on visibility restore", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;

    const makeView = (output: string): SetupView => ({
      run: {
        state: "running",
        startedMs: Date.now() - 1000,
        output,
        outputStart: "0",
        outputEnd: String(output.length),
      },
      output,
      truncated: false,
    });

    await act(async () => {
      root = createRoot(container);
      root.render(<WorktreeSetupLine view={makeView("booting\n")} onDismiss={() => {}} />);
    });

    // Open details disclosure so the log <pre> mounts.
    const toggle = container.querySelector<HTMLButtonElement>("button[aria-expanded]");
    expect(toggle).toBeTruthy();
    await act(async () => {
      toggle!.click();
    });

    const log = container.querySelector<HTMLPreElement>("pre")!;
    expect(log).toBeTruthy();

    let reads = 0;
    let metrics = { scrollHeight: 260, clientHeight: 120 };
    defineScrollMetrics(
      log,
      () => metrics,
      () => {
        reads += 1;
      },
    );
    log.scrollTop = 0;

    setDocumentHidden(doc, true);
    reads = 0;
    metrics = { scrollHeight: 520, clientHeight: 120 };

    await act(async () => {
      root!.render(<WorktreeSetupLine view={makeView("booting\ninstalling deps\ndone\n")} onDismiss={() => {}} />);
    });
    expect(reads).toBe(0);
    expect(log.scrollTop).toBe(0);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(reads).toBeGreaterThan(0);
    expect(log.scrollTop).toBe(520);
  });

  test("GoBack defers overflowing build-list thumb flash while hidden and flashes once on visibility restore", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    const strings = { language: "en", t: (key: string) => key, format: (key: string) => key };
    const builds = [
      {
        build: "101",
        date: "2026-12-28",
        version: "2.0.0-nightly.101",
        titles: ["fix a"],
        installed: false,
        kept: true,
        switchable: true,
        pulled: false,
      },
      {
        build: "100",
        date: "2026-12-27",
        version: "2.0.0-nightly.100",
        titles: ["fix b"],
        installed: false,
        kept: true,
        switchable: true,
        pulled: false,
      },
    ];
    const actions = {
      openChangelog: () => undefined,
      goBack: () => Promise.resolve(null),
      builds: () => Promise.resolve(builds),
    };

    setDocumentHidden(doc, true);
    await act(async () => {
      root = createRoot(container);
      root.render(
        <GoBack
          look="list"
          builds={builds}
          goBack={{ build: "101", label: "nightly 101", kept: true, title: "Go Back" }}
          running={false}
          strings={strings}
          actions={actions}
        />,
      );
    });

    const list = container.querySelector<HTMLElement>(".wn-goback-builds")!;
    expect(list).toBeTruthy();

    let reads = 0;
    defineScrollMetrics(
      list,
      () => ({ scrollHeight: 400, clientHeight: 120 }),
      () => {
        reads += 1;
      },
    );

    // While hidden, no thumb flash should fire.
    expect(list.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
    expect(reads).toBe(0);

    // Becoming visible triggers the deferred overflow check and marks scrolling once.
    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(reads).toBeGreaterThan(0);
    expect(list.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  });
});
