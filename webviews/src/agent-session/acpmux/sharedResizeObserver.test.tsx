// l10n-allow-file: test fixture text, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";
import {
  createSharedResizeBatchObserver,
  createSharedResizeObserver,
  hasDeliveredInitialResize,
  hasResizeObserver,
  observeElementResize,
  observeElementResizeBatch,
  sharedResizeObserverTargetCount,
} from "../../ui/sharedResizeObserver";
import type { AcpmuxRow } from "./model";
import type { SetupView } from "./worktreeSetupModel";

const [{ AgentMessageRow }, { RunScroll }, { Thinking }, { SubagentTranscript }, { SetupDetails }] =
  await importWithDom(() =>
    Promise.all([
      import("./conversation/AgentMessageRow"),
      import("./conversation/RunScroll"),
      import("./conversation/Thinking"),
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

function installMockResizeObserver() {
  const instances: TrackedObserver[] = [];
  class MockResizeObserver {
    private readonly record: TrackedObserver;
    constructor(callback: ResizeObserverCallback) {
      this.record = { callback, targets: new Set(), self: this as unknown as ResizeObserver };
      instances.push(this.record);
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
  Object.defineProperty(dom!.window, "ResizeObserver", {
    configurable: true,
    writable: true,
    value: MockResizeObserver,
  });
  scope.ResizeObserver = MockResizeObserver;
  return {
    MockResizeObserver: MockResizeObserver as unknown as typeof ResizeObserver,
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

test("Thinking shares the per-window ResizeObserver hub with sibling conversation rows and releases all targets on unmount", async () => {
  const { MockResizeObserver, instances } = installMockResizeObserver();
  await act(async () => {
    root!.render(
      <div>
        <Thinking since={0} now={() => 2_400} doing="Read a.ts" doingAt={1} />
        <Thinking since={0} now={() => 2_400} doing="Read b.ts" doingAt={2} />
        {Array.from({ length: 10 }, (_, i) => (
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
        {Array.from({ length: 8 }, (_, i) => (
          <RunScroll key={`run-${i}`}>
            <p>run {i}</p>
          </RunScroll>
        ))}
      </div>,
    );
  });

  expect(instances).toHaveLength(1);
  expect(sharedResizeObserverTargetCount(MockResizeObserver)).toBeGreaterThanOrEqual(20);

  await act(async () => root!.unmount());
  root = undefined;
  expect(sharedResizeObserverTargetCount(MockResizeObserver)).toBe(0);
  expect(instances[0]!.targets.size).toBe(0);
});

test("sharedResizeObserver executes all Phase 1 reads before Phase 2 deferred writes and batches multi-target entries", () => {
  const { MockResizeObserver, instances, fire } = installMockResizeObserver();
  const doc = dom!.window.document;
  const a = doc.createElement("div");
  const b = doc.createElement("div");
  const c = doc.createElement("div");
  doc.body.append(a, b, c);

  const log: string[] = [];
  const batchCounts: number[] = [];
  const onBatch = (entries: readonly ResizeObserverEntry[]) => {
    batchCounts.push(entries.length);
    log.push("read:batch");
    return () => log.push("write:batch");
  };
  const stopA = observeElementResizeBatch(a, onBatch);
  const stopB = observeElementResizeBatch(b, onBatch);
  const stopC = observeElementResize(c, () => {
    log.push("read:single");
    return () => log.push("write:single");
  });

  expect(instances).toHaveLength(1);
  expect(hasResizeObserver(a)).toBe(true);
  fire();
  expect(batchCounts).toEqual([2]);
  expect(log).toEqual(["read:single", "read:batch", "write:single", "write:batch"]);

  stopA();
  stopB();
  stopC();
  expect(sharedResizeObserverTargetCount(MockResizeObserver)).toBe(0);
});

test("createSharedResizeObserver and createSharedResizeBatchObserver share one native observer and track initial delivery", () => {
  const { MockResizeObserver, instances, fire } = installMockResizeObserver();
  const doc = dom!.window.document;
  const a = doc.createElement("div");
  const b = doc.createElement("div");
  const c = doc.createElement("div");
  doc.body.append(a, b, c);

  let singleCalls = 0;
  const batchSizes: number[] = [];
  const single = createSharedResizeObserver(() => {
    singleCalls += 1;
  });
  const batch = createSharedResizeBatchObserver((entries) => {
    batchSizes.push(entries.length);
  });

  single.observe(a);
  single.observe(a); // idempotent
  single.observe(b);
  batch.observe(b);
  batch.observe(c);

  expect(instances).toHaveLength(1);
  expect(sharedResizeObserverTargetCount(MockResizeObserver)).toBe(3);
  expect(hasDeliveredInitialResize(b)).toBe(false);

  fire();
  expect(singleCalls).toBe(1);
  expect(batchSizes).toEqual([2]);
  expect(hasDeliveredInitialResize(b)).toBe(true);

  batch.unobserve(c);
  expect(sharedResizeObserverTargetCount(MockResizeObserver)).toBe(2);
  expect(hasDeliveredInitialResize(c)).toBe(false);

  single.disconnect();
  batch.disconnect();
  expect(sharedResizeObserverTargetCount(MockResizeObserver)).toBe(0);
  expect(hasDeliveredInitialResize(b)).toBe(false);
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

  scrollTop = 100;
  for (let i = 0; i < 50; i += 1) {
    scroller.dispatchEvent(new dom!.window.Event("scroll"));
  }
  expect(scrollHeightReads).toBe(0);
  expect(clientHeightReads).toBe(0);
  expect(raf.pending()).toBe(1);

  await act(async () => {
    root!.render(<SubagentTranscript rows={[...rows1, makeRow("r3", "more")]} running />);
  });
  expect(scrollTop).toBe(100);
  expect(raf.pending()).toBe(0);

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

  scrollTop = 40;
  for (let i = 0; i < 50; i += 1) {
    pre.dispatchEvent(new dom!.window.Event("scroll"));
  }
  expect(scrollHeightReads).toBe(0);
  expect(clientHeightReads).toBe(0);
  expect(raf.pending()).toBe(1);

  await act(async () => {
    root!.render(<SetupDetails view={makeView("line 1\nline 2\n")} now={2500} hasScript />);
  });
  expect(scrollTop).toBe(40);
  expect(raf.pending()).toBe(0);

  scrollTop = 300;
  pre.dispatchEvent(new dom!.window.Event("scroll"));
  raf.flush();
  await act(async () => {
    root!.render(<SetupDetails view={makeView("line 1\nline 2\nline 3\n")} now={3000} hasScript />);
  });
  expect(scrollTop).toBe(400);
});
