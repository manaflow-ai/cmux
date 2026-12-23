// l10n-allow-file: test fixture text, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";
import { hasResizeObserver, observeResize } from "./sharedResizeObserver";
import type { AcpmuxRow } from "./model";
import type { SetupView } from "./worktreeSetupModel";

const [
  { AgentMessageRow },
  { ClampedText },
  { NextStepCard },
  { RunScroll },
  { Cut },
  { AskWell },
  { SubagentTranscript },
  { SetupDetails },
] = await importWithDom(() =>
  Promise.all([
    import("./conversation/AgentMessageRow"),
    import("./conversation/ClampedText"),
    import("./conversation/NextStepCard"),
    import("./conversation/RunScroll"),
    import("./conversation/SubsessionCallCard"),
    import("./permissions/AskCard"),
    import("./backgroundTasks/SubagentTranscript"),
    import("./worktreeSetup"),
  ]),
);

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

type TrackedObserver = {
  callback: ResizeObserverCallback;
  targets: Set<Element>;
  self: ResizeObserver;
};

function installMockResizeObserver(options?: { syncOnObserve?: "empty" | "untargeted" | "targeted" }) {
  const instances: TrackedObserver[] = [];
  class MockResizeObserver {
    private readonly record: TrackedObserver;
    constructor(callback: ResizeObserverCallback) {
      this.record = { callback, targets: new Set(), self: this as unknown as ResizeObserver };
      instances.push(this.record);
    }
    observe(target: Element) {
      this.record.targets.add(target);
      if (options?.syncOnObserve === "empty") {
        this.record.callback([], this.record.self);
      } else if (options?.syncOnObserve === "untargeted") {
        this.record.callback([{} as ResizeObserverEntry], this.record.self);
      } else if (options?.syncOnObserve === "targeted") {
        this.record.callback([{ target } as ResizeObserverEntry], this.record.self);
      }
    }
    unobserve(target: Element) {
      this.record.targets.delete(target);
    }
    disconnect() {
      this.record.targets.clear();
    }
  }
  Object.defineProperty(dom!.window, "ResizeObserver", {
    configurable: true,
    writable: true,
    value: MockResizeObserver,
  });
  scope.ResizeObserver = MockResizeObserver;
  return {
    MockResizeObserver,
    instances,
    fire(entries?: ResizeObserverEntry[]) {
      for (const inst of instances) {
        const payload =
          entries ??
          [...inst.targets].map(
            (target) =>
              ({
                target,
                contentRect: { width: 320, height: 48 },
                borderBoxSize: [{ inlineSize: 320, blockSize: 48 }],
              }) as unknown as ResizeObserverEntry,
          );
        inst.callback(payload, inst.self);
      }
    },
  };
}

function installManualRaf() {
  let nextId = 1;
  const queue = new Map<number, FrameRequestCallback>();
  const raf = (cb: FrameRequestCallback): number => {
    const id = nextId++;
    queue.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    queue.delete(id);
  };
  Object.defineProperty(dom!.window, "requestAnimationFrame", { configurable: true, writable: true, value: raf });
  Object.defineProperty(dom!.window, "cancelAnimationFrame", { configurable: true, writable: true, value: caf });
  scope.requestAnimationFrame = raf;
  scope.cancelAnimationFrame = caf;
  return {
    pending: () => queue.size,
    flush() {
      const batch = [...queue.values()];
      queue.clear();
      for (const cb of batch) cb(16);
    },
  };
}

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

test("20 mounted conversation rows share a single ResizeObserver and release every target on unmount", async () => {
  const { instances } = installMockResizeObserver();
  await act(async () => {
    root!.render(
      <div>
        {Array.from({ length: 4 }, (_, i) => (
          <AgentMessageRow
            key={`msg-${i}`}
            direction="sent"
            icon={<span>i</span>}
            sentence={"Sent to \0"}
            name={`agent-${i}`}
            preview={`Preview text ${i}`}
            label={`Sent to agent-${i}`}
            open={false}
            onToggle={() => {}}
            body={<p>body</p>}
          />
        ))}
        {Array.from({ length: 4 }, (_, i) => (
          <ClampedText key={`clamp-${i}`} expanded={false} onExpand={() => {}} watch={i} className="cv-msg">
            <p>Clamped message {i}</p>
          </ClampedText>
        ))}
        {Array.from({ length: 4 }, (_, i) => (
          <RunScroll key={`run-${i}`}>
            <p>run {i}</p>
          </RunScroll>
        ))}
        {Array.from({ length: 4 }, (_, i) => (
          <Cut key={`cut-${i}`} text={`reply ${i}`} disclosureKey={`cut-${i}`} />
        ))}
        {Array.from({ length: 2 }, (_, i) => (
          <NextStepCard
            key={`next-${i}`}
            ask={{ tag: "next-step", question: `Continue ${i}?`, options: [{ label: "Yes" }], rest: "" }}
            onAnswer={async () => {}}
          />
        ))}
        {Array.from({ length: 2 }, (_, i) => (
          <AskWell key={`well-${i}`} kind="code" expanded={false}>
            <pre>echo {i}</pre>
          </AskWell>
        ))}
      </div>,
    );
  });

  expect(instances).toHaveLength(1);
  expect(instances[0]!.targets.size).toBeGreaterThanOrEqual(20);

  await act(async () => root!.unmount());
  root = undefined;
  expect(instances[0]!.targets.size).toBe(0);
});

test("batches all listener reads before deferred writes and deduplicates multi-target callbacks", () => {
  const { instances, fire } = installMockResizeObserver();
  const doc = dom!.window.document;
  const a = doc.createElement("div");
  const b = doc.createElement("div");
  const c = doc.createElement("div");
  doc.body.append(a, b, c);

  const log: string[] = [];
  const multiEntries: number[] = [];
  const stop1 = observeResize([a, b], (entries) => {
    multiEntries.push(entries.length);
    log.push("read:ab");
    return () => log.push("write:ab");
  });
  const stop2 = observeResize(c, () => {
    log.push("read:c");
    return () => log.push("write:c");
  });

  expect(instances).toHaveLength(1);
  fire();
  expect(multiEntries).toEqual([2]);
  expect(log).toEqual(["read:ab", "read:c", "write:ab", "write:c"]);

  stop1();
  stop2();
  expect(instances[0]!.targets.size).toBe(0);
});

test("replaces cached observer when ResizeObserver constructor is swapped and handles sync empty mocks safely", () => {
  const first = installMockResizeObserver({ syncOnObserve: "empty" });
  const doc = dom!.window.document;
  const el1 = doc.createElement("div");
  const el2 = doc.createElement("div");
  doc.body.append(el1, el2);

  let hits1 = 0;
  let hits2 = 0;
  const stop1 = observeResize(el1, () => {
    hits1 += 1;
  });
  expect(hits1).toBe(1);

  // Observing el2 with a sync empty mock must only fire el2's listener, not wake el1.
  const stop2 = observeResize(el2, () => {
    hits2 += 1;
  });
  expect(hits1).toBe(1);
  expect(hits2).toBe(1);
  expect(first.instances).toHaveLength(1);

  stop1();
  stop2();

  // Swapping the window ResizeObserver constructor allocates a new shared observer for the new ctor.
  const second = installMockResizeObserver();
  let hits3 = 0;
  const stop3 = observeResize(el1, () => {
    hits3 += 1;
  });
  expect(second.instances).toHaveLength(1);
  second.fire();
  expect(hits3).toBe(1);
  stop3();

  // Missing ResizeObserver gracefully returns a no-op.
  Object.defineProperty(dom!.window, "ResizeObserver", { configurable: true, writable: true, value: undefined });
  delete scope.ResizeObserver;
  expect(hasResizeObserver(el1)).toBe(false);
  const stopNoop = observeResize(el1, () => {
    hits3 += 1;
  });
  stopNoop();
  expect(hits3).toBe(1);
});

test("SubagentTranscript rAF-coalesces scroll geometry reads and preserves scroll-up before a streaming commit", async () => {
  const raf = installManualRaf();
  const makeRow = (id: string, text: string): AcpmuxRow => ({
    id,
    kind: "assistant",
    text,
    version: 1,
    at: 1000,
  });
  const rows1 = [makeRow("r1", "hello"), makeRow("r2", "world")];
  await act(async () => {
    root!.render(<SubagentTranscript rows={rows1} running />);
  });
  const scroller = container.querySelector<HTMLElement>(".acpmux-bg__transcript")!;

  let scrollHeightReads = 0;
  let clientHeightReads = 0;
  let scrollTop = 500;
  Object.defineProperty(scroller, "scrollHeight", {
    configurable: true,
    get: () => {
      scrollHeightReads += 1;
      return 700;
    },
  });
  Object.defineProperty(scroller, "clientHeight", {
    configurable: true,
    get: () => {
      clientHeightReads += 1;
      return 200;
    },
  });
  Object.defineProperty(scroller, "scrollTop", {
    configurable: true,
    get: () => scrollTop,
    set: (value: number) => {
      scrollTop = value;
    },
  });

  // Burst of 50 scroll events must perform zero synchronous scrollHeight/clientHeight reads.
  scrollTop = 100;
  for (let i = 0; i < 50; i += 1) {
    scroller.dispatchEvent(new dom!.window.Event("scroll"));
  }
  expect(scrollHeightReads).toBe(0);
  expect(clientHeightReads).toBe(0);
  expect(raf.pending()).toBe(1);

  // Even if a new streaming row commits BEFORE rAF fires, the pending scroll read flushes first
  // so the user who scrolled up to scrollTop=100 is NOT snapped back to the bottom (700).
  await act(async () => {
    root!.render(<SubagentTranscript rows={[...rows1, makeRow("r3", "more")]} running />);
  });
  expect(scrollTop).toBe(100);
  expect(raf.pending()).toBe(0);

  // Scrolling back to bottom and flushing rAF resumes auto-pinning on the next row.
  scrollTop = 500;
  scroller.dispatchEvent(new dom!.window.Event("scroll"));
  expect(raf.pending()).toBe(1);
  raf.flush();
  expect(raf.pending()).toBe(0);
  await act(async () => {
    root!.render(<SubagentTranscript rows={[...rows1, makeRow("r3", "more"), makeRow("r4", "latest")]} running />);
  });
  expect(scrollTop).toBe(700);
});

test("worktreeSetup SetupDetails rAF-coalesces scroll reads and preserves pin-to-bottom across output updates", async () => {
  const raf = installManualRaf();
  const makeView = (output: string): SetupView => ({
    run: {
      state: "running",
      setup: "bun install",
      startedMs: 1000,
      output,
      outputStart: "0",
      outputEnd: String(output.length),
    },
    output,
    read: true,
  });
  await act(async () => {
    root!.render(<SetupDetails view={makeView("line 1\n")} now={2000} hasScript />);
  });
  const pre = container.querySelector<HTMLElement>(".acpmux-worktree-setup__output")!;

  let scrollHeightReads = 0;
  let clientHeightReads = 0;
  let scrollTop = 300;
  Object.defineProperty(pre, "scrollHeight", {
    configurable: true,
    get: () => {
      scrollHeightReads += 1;
      return 400;
    },
  });
  Object.defineProperty(pre, "clientHeight", {
    configurable: true,
    get: () => {
      clientHeightReads += 1;
      return 100;
    },
  });
  Object.defineProperty(pre, "scrollTop", {
    configurable: true,
    get: () => scrollTop,
    set: (value: number) => {
      scrollTop = value;
    },
  });

  // 50 scroll ticks -> 0 synchronous layout reads, 1 queued rAF.
  scrollTop = 40;
  for (let i = 0; i < 50; i += 1) {
    pre.dispatchEvent(new dom!.window.Event("scroll"));
  }
  expect(scrollHeightReads).toBe(0);
  expect(clientHeightReads).toBe(0);
  expect(raf.pending()).toBe(1);

  // Output arrives before rAF: flushes pending scroll state and does NOT yank user back to 400.
  await act(async () => {
    root!.render(<SetupDetails view={makeView("line 1\nline 2\n")} now={2500} hasScript />);
  });
  expect(scrollTop).toBe(40);
  expect(raf.pending()).toBe(0);

  // User scrolls back to bottom -> rAF marks pinned -> next output pins to bottom (400).
  scrollTop = 300;
  pre.dispatchEvent(new dom!.window.Event("scroll"));
  raf.flush();
  await act(async () => {
    root!.render(<SetupDetails view={makeView("line 1\nline 2\nline 3\n")} now={3000} hasScript />);
  });
  expect(scrollTop).toBe(400);
});
