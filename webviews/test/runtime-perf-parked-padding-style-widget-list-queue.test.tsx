import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, createElement, type ReactElement } from "react";
import { CLOUD_SIZES } from "../src/agent-session/acpmux/cloudPlans";
import { createRoot, type Root } from "react-dom/client";
import {
  cloudV2MachineById,
  cloudV2MachineFolders,
  cloudV2MachinesCall,
  cloudV2Plan,
  isCloudV2Machine,
  resetCloudV2MachinesForTest,
} from "../src/agent-session/acpmux/cloudV2Machines";
import { composerCopy, immediateCopyHtml } from "../src/agent-session/acpmux/composer/composerCopy";
import { readRun, runReducer, shareLine } from "../src/agent-session/acpmux/conversation/customizeRun";
import { useListClient } from "../src/agent-session/acpmux/list/useListClient";
import { DotSwitch } from "../src/agent-session/acpmux/newtab/StyleSwitch";
import { GridWidgetFrame } from "../src/agent-session/acpmux/newtab/WidgetEditing";
import { isOlderDaemon, queueReasons, readQueue } from "../src/agent-session/acpmux/queue/queueModel";
import { chiefTasks } from "../src/pages/home-channels/chiefTasks";
import {
  layoutFromSwitches,
  problemPlace,
  readMap,
  refusalProblems,
  usedTokens,
  writeMap,
} from "../src/pages/settings/rowLayout";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";

const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const scope = globalThis as Record<string, unknown>;
const saved: Array<[string, boolean, unknown]> = [];
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MouseEvent: dom.window.MouseEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  MutationObserver: dom.window.MutationObserver,
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const [key, value] of Object.entries(replacements)) {
  saved.push([key, key in scope, scope[key]]);
  scope[key] = value;
}

const cleanups: Array<() => void> = [];

afterEach(() => {
  while (cleanups.length > 0) cleanups.pop()?.();
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
  window.localStorage.clear();
  resetCloudV2MachinesForTest();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMicrotasks(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

function mount(element: ReactElement): { container: HTMLDivElement; unmount: () => void } {
  const container = document.createElement("div");
  document.body.appendChild(container);
  let root: Root | undefined;
  act(() => {
    root = createRoot(container);
    root.render(element);
  });
  const unmount = () => {
    act(() => {
      root?.unmount();
    });
    container.remove();
  };
  cleanups.push(unmount);
  return { container, unmount };
}

function installRafStub() {
  const prevRaf = globalThis.requestAnimationFrame;
  const prevCaf = globalThis.cancelAnimationFrame;
  const prevWinRaf = window.requestAnimationFrame;
  const prevWinCaf = window.cancelAnimationFrame;

  let nextId = 1;
  const queued = new Map<number, FrameRequestCallback>();
  const cancelled: number[] = [];

  const raf = ((cb: FrameRequestCallback) => {
    const id = nextId++;
    queued.set(id, cb);
    return id;
  }) as typeof requestAnimationFrame;
  const caf = ((id: number) => {
    if (queued.delete(id)) cancelled.push(id);
  }) as typeof cancelAnimationFrame;

  globalThis.requestAnimationFrame = raf;
  globalThis.cancelAnimationFrame = caf;
  window.requestAnimationFrame = raf;
  window.cancelAnimationFrame = caf;

  cleanups.push(() => {
    globalThis.requestAnimationFrame = prevRaf;
    globalThis.cancelAnimationFrame = prevCaf;
    window.requestAnimationFrame = prevWinRaf;
    window.cancelAnimationFrame = prevWinCaf;
  });

  const runBatch = () => {
    const entries = [...queued.entries()];
    queued.clear();
    for (const [, cb] of entries) cb(performance.now());
  };

  return { queued, cancelled, runBatch };
}

describe("PR #2ay parked-tab rAF deferral across DotSwitch, GridWidgetFrame, and useListClient", () => {
  test("DotSwitch cancels pick rAF on unmount/hide and catches up on reveal", async () => {
    const stub = installRafStub();
    let pointerPicks = 0;

    const view = mount(
      createElement(DotSwitch, {
        options: ["a", "b"] as const,
        current: "a",
        label: "Style",
        name: (o: string) => o,
        travel: "none",
        onPick: () => {},
        onCancel: () => {},
        onPointerPick: () => {
          pointerPicks++;
        },
      }),
    );

    const radios = view.container.querySelectorAll<HTMLInputElement>('input[type="radio"]');
    const second = radios[1]!;

    // Trigger pointer pick while parked -> schedules no rAF until revealed.
    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    act(() => {
      second.closest("label")!.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true }));
      second.click();
    });
    expect(stub.queued.size).toBe(0);
    expect(pointerPicks).toBe(0);

    // Reveal queues rAF and fires pointer pick callback.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runBatch();
    });
    expect(pointerPicks).toBe(1);

    // Rapid pick then unmount cancels queued rAF without firing.
    act(() => {
      second.closest("label")!.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true }));
      second.click();
    });
    expect(stub.queued.size).toBe(1);
    view.unmount();
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);
  });

  test("GridWidgetFrame defers Option-Arrow focus rAF while parked and catches up on reveal", async () => {
    const stub = installRafStub();
    const moves: Array<[string, string[]]> = [];

    const view = mount(
      <GridWidgetFrame
        id="w1"
        label="Widget One"
        order={["w1", "w2"]}
        size={"2x1" as never}
        sizes={["1x1", "2x1"] as never}
        look="chips"
        onRemove={() => {}}
        onMove={(instance, order) => moves.push([instance, order])}
        onResize={() => {}}
      >
        <span>body</span>
      </GridWidgetFrame>,
    );

    const frame = view.container.querySelector<HTMLElement>(".nt-widget-frame")!;

    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    act(() => {
      frame.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, altKey: true, key: "ArrowRight" }));
    });
    expect(moves).toEqual([["w1", ["w2", "w1"]]]);
    expect(stub.queued.size).toBe(0);

    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runBatch();
    });
    expect(document.activeElement).toBe(frame);
  });

  test("useListClient defers viewed() rAF while parked, cancels on hide, and catches up on reveal", async () => {
    const stub = installRafStub();
    let seenCalls = 0;
    const rows = [{ id: "r1", kind: "user", at: 1, version: 1 }] as never[];
    const engine = {
      following: true,
      onScreen: () => ({ first: 0, last: 1, rows, sessionId: "s1" }),
      pin: () => true,
    };

    let api: ReturnType<typeof useListClient> | undefined;
    function Harness() {
      api = useListClient(engine, {
        sessionId: "s1",
        following: true,
        canLoadNewer: false,
        onSeenRows: () => {
          seenCalls++;
        },
        onKeepFrom: undefined,
        onLoadNewer: undefined,
        onReturnToLatest: undefined,
        sends: 0,
        focusComposer: undefined,
      });
      return createElement("div");
    }

    document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
    mount(createElement(Harness));
    expect(stub.queued.size).toBe(0);
    expect(seenCalls).toBe(0);

    // Reveal queues rAF; hide before rAF runs cancels it.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);

    // Reveal again catches up and reports seen rows once.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runBatch();
    });
    expect(seenCalls).toBe(1);
    expect(api).toBeDefined();
  });
});

describe("PR #2ay zero-flatMap and hoisted-regex hot-path helpers", () => {
  test("composerCopy and immediateCopyHtml build copy payload and HTML without wrapper arrays", () => {
    const staged = [
      { id: "a1", name: "shot.png", mimeType: "image/png", data: "AAAA" },
      { id: "a2", name: "icon.svg", mimeType: "image/svg+xml", data: "BBBB" },
    ] as never;
    const copy = composerCopy([{ text: "Hi & <" }, { id: "a1" }], true, staged);
    expect(copy?.items.length).toBe(2);
    const html = immediateCopyHtml(copy!);
    expect(html).toContain("&amp; &lt;");
    expect(html).toContain("data:image/png;base64,AAAA");
    expect(html).not.toContain("svg");
  });

  test("queueModel readQueue, queueReasons, and isOlderDaemon", () => {
    const reply = readQueue(
      {
        now: 1000,
        peersOmitted: ["mac-2", { name: "mac-3" }, null],
        items: [
          {
            id: "p1",
            kind: "approval",
            sessionId: "s1",
            title: "Chat",
            ask: "Run?",
            at: 900,
            score: 10,
            impact: 2,
            impactReasons: ["blocksTurn", "queuedPrompts:3", "costUsd:1.5", "age", "bad:0"],
            options: [{ optionId: "o1", name: "Allow", kind: "allow_once" }, { bad: true }],
          },
          {
            id: "pr:1",
            kind: "pr",
            sessionId: "s2",
            title: "PR",
            ask: "Review",
            at: 950,
            score: 5,
            prUrl: "https://example.com/pr/1",
          },
        ],
      },
      1000,
    );
    expect(reply.peersOmitted).toEqual(["mac-2", "mac-3"]);
    expect(reply.items.length).toBe(2);
    expect(reply.items[1]!.id).toBe("pr:1@/s2");
    expect(queueReasons(reply.items[0]!)).toEqual([
      { kind: "blocksTurn" },
      { kind: "queuedPrompts", n: 3 },
      { kind: "costUsd", usd: 1.5 },
      { kind: "age" },
    ]);
    expect(isOlderDaemon(new Error("Method not found"))).toBe(true);
  });

  test("customizeRun readRun, runReducer, and shareLine", () => {
    expect(readRun({ customize: "go", target: "pr:42" })).toEqual({ customize: "go", target: "pr:42" });
    expect(readRun({ customize: "go", target: "branch:main" })).toBeUndefined();
    const tried = runReducer(
      { phase: "idle", back: "idle", failed: false },
      { type: "done", run: { customize: "try", target: "pr:99" }, ok: true },
    );
    expect(tried).toEqual({ phase: "tried", back: "tried", failed: false, target: "pr:99", pr: "pr:99" });
    expect(shareLine("pr:99")).toBe("cmux customize try pr:99");
    expect(shareLine("dir:/tmp")).toBeUndefined();
  });

  test("cloudV2Machines O(1) knownById lookup, cloudV2Plan, and cloudV2MachineFolders", async () => {
    expect(
      cloudV2Plan({
        "cmux.cloud": {
          machines: {
            sizes: [
              { id: CLOUD_SIZES[0], allowed: true },
              { id: CLOUD_SIZES[1], allowed: true },
              { id: CLOUD_SIZES[2], allowed: false },
            ],
          },
        },
      }),
    ).toEqual({ state: "active", max_size: CLOUD_SIZES[1] });

    const call = cloudV2MachinesCall(
      {
        on: () => true,
        told: async (heard) => {
          heard({
            "cmux.cloud": {
              machines: {
                machines: [
                  { id: "m1", name: "Box 1", stage: "ready", folders: ["/home/cmux/repo"] },
                  { id: "m2", name: "Box 2", stage: "failed", folders: ["/home/cmux/dead"] },
                ],
              },
            },
          });
        },
        ask: async () => ({}),
        confirmDelete: () => true,
      },
      async () => ({}),
    );
    await call("cloudMachine.list", {});
    expect(isCloudV2Machine("m1")).toBe(true);
    expect(isCloudV2Machine("missing")).toBe(false);
    expect(cloudV2MachineById("m1")?.name).toBe("Box 1");
    const folders = cloudV2MachineFolders(
      (id) => `peer:${id}`,
      (p) => p,
    );
    expect(folders.map((f) => f.id)).toEqual(["/home/cmux/repo"]);
  });

  test("chiefTasks pre-sorted fast path & rowLayout Set lookups and parsers", () => {
    const tasks = chiefTasks(
      [
        {
          run: { id: "r1", author: "chief-1", startedAt: 100 },
          steps: [
            {
              kind: "tool",
              at: 100,
              tool: { name: "spawn", input: { tasks: ["Title: Audit"] }, output: "- a1: hidden: ok" },
            },
            { kind: "note", at: 200, text: "[a1] (stopped by user)" },
          ],
        } as never,
      ],
      250,
    );
    expect(tasks.length).toBe(1);
    expect(tasks[0]!.state).toBe("stopped");
    expect(tasks[0]!.result).toBe("stopped by user");

    const layout = layoutFromSwitches((key) =>
      key === "sidebar.workspaceRow.secondLineOrder"
        ? ["branch", "directory"]
        : key === "sidebar.workspaceRow.icon" ||
          key === "sidebar.workspaceRow.branch" ||
          key === "sidebar.workspaceRow.directory",
    );
    expect(layout.slots.has("icon")).toBe(true);
    expect(usedTokens(layout).has("branch")).toBe(true);
    const written = writeMap({}, "agent", layout);
    expect(readMap(written).length).toBe(1);
    expect(problemPlace("sidebar.workspaceRow.linesByKind.agent[1][0]")).toEqual({
      key: "sidebar.workspaceRow.linesByKind",
      entry: "agent",
      line: 1,
      index: 0,
    });
    expect(refusalProblems({ problems: [{ at: "x", why: "bad", token: "log" }, null] })).toEqual([
      { at: "x", why: "bad", token: "log" },
    ]);
  });
});
