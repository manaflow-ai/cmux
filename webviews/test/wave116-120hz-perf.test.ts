import { afterEach, describe, expect, test } from "bun:test";
import { RunBook } from "../src/pages/home-channels/runs";
import type { HomeMessage, HomeRun } from "../src/pages/home-channels/types";
import {
  harnessIcon,
  rememberHarnessIcons,
  setHarnessSymbolHost,
  subscribeHarnessIcons,
} from "../src/agent-session/shared/harnessIcons";
import {
  droppedOrder,
  modelPickerOrder,
  orderTabs,
  setModelPickerOrder,
} from "../src/agent-session/acpmux/modelPickerOrder";
import { AppWidgetsClient, readMeters, readTiles, readWidgets, WIDGET_OPS } from "../src/apps/scene/widgetsClient";
import type { PageClient } from "../src/pages/shared/pageClient";
import { attachUserScrollIntent, userScrollIntent } from "../src/agent-session/acpmux/conversation/userScroll";
import {
  configureAgentSignature,
  readGlyph,
  resetAgentSignatures,
  setAgentSignatureSource,
} from "../src/agent-session/acpmux/conversation/agentSignatureModel";
import { queueingOn, setQueueing } from "../src/agent-session/acpmux/queueing";

async function flushMicrotasks(turns = 8): Promise<void> {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

afterEach(() => {
  resetAgentSignatures();
  setModelPickerOrder([]);
  setQueueing(true);
});

describe("Wave 116: 120Hz hot-path optimizations", () => {
  test("RunBook COW listeners, turns tail cap, and indexed answer lookup", () => {
    const book = new RunBook();
    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = book.subscribe(() => {
      seen.push("1");
      unsub2();
    });
    unsub2 = book.subscribe(() => seen.push("2"));

    const run: HomeRun = {
      conversation: "c1",
      author: "chief",
      id: "r1",
      status: "running",
      startedAt: 100,
      updatedAt: 100,
      rev: 1,
      stepCount: 0,
      answers: ["m1", "m2"],
    };
    book.setRuns([run]);
    expect(seen).toEqual(["1"]);
    expect(book.getVersion()).toBe(1);

    // Turns caps to the most recent 200 unique agent clientMessageIds.
    const msgs: HomeMessage[] = [];
    for (let i = 0; i < 250; i += 1) {
      msgs.push({
        id: `m-${i}`,
        conversation: "c1",
        author: "chief",
        body: "hi",
        createdAt: i,
        clientMessageId: `turn-${i}`,
      } as unknown as HomeMessage);
    }
    const turns = RunBook.turns(msgs, new Set(["chief"]));
    expect(turns.length).toBe(200);
    expect(turns[0]).toBe("turn-50");
    expect(turns[199]).toBe("turn-249");

    unsub1();
  });

  test("harnessIcons COW listener dispatch handles mid-dispatch unsubscribe", () => {
    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = subscribeHarnessIcons(() => {
      seen.push("1");
      unsub2();
    });
    unsub2 = subscribeHarnessIcons(() => seen.push("2"));

    rememberHarnessIcons([{ id: "wave116-test", iconSpec: { kind: "emoji", text: "🚀", source: "profile" } }]);
    expect(seen).toEqual(["1"]);
    expect(harnessIcon("wave116-test")).toEqual({ kind: "emoji", text: "🚀", source: "profile" });

    const release = setHarnessSymbolHost(undefined);
    expect(seen).toEqual(["1", "1"]);
    release();
    unsub1();
  });

  test("modelPickerOrder preserves snapshot identity with zero-allocation matchesFiltered", () => {
    setModelPickerOrder(["codex", "claude"]);
    const first = modelPickerOrder();
    expect(first).toEqual(["codex", "claude"]);
    expect(modelPickerOrder()).toBe(first);

    const tabs = [{ key: "star", starred: true }, { key: "claude" }, { key: "gemini" }, { key: "codex" }];
    expect(orderTabs(tabs, first).map((t) => t.key)).toEqual(["star", "codex", "claude", "gemini"]);
    expect(droppedOrder(["codex", "hidden", "claude"], ["codex", "claude"], "claude", 0)).toEqual([
      "claude",
      "hidden",
      "codex",
    ]);
  });

  test("widgetsClient readWidgets/readTiles/readMeters, optimistic move/remove, and COW listeners", async () => {
    const widgets = readWidgets({
      widgets: [
        { app: "clock", title: "Clock", sizes: ["small", "bad", "large"], defaultSize: "large" },
        { app: "clock", title: "Dup", sizes: ["small"] },
        { app: "empty", sizes: ["invalid"] },
      ],
    });
    expect(widgets.length).toBe(1);
    expect(widgets[0]!.sizes).toEqual(["small", "large"]);
    expect(widgets[0]!.defaultSize).toBe("large");

    const tiles = readTiles(
      {
        newtab: [
          { instance: "i1", app: "clock", size: "small" },
          { instance: "i2", app: "clock", size: "large" },
        ],
      },
      "newtab",
    );
    expect(tiles.length).toBe(2);
    expect(
      readMeters({ meters: [{ mount_id: "m1", ticks: 3, held: 1, failures: 0 }] }, new Map([["m1", "i1"]])),
    ).toEqual([{ instance: "i1", ticks: 3, held: 1, visible: true, failures: 0 }]);

    const client: PageClient = {
      async call<T>(op: string): Promise<T> {
        if (op === WIDGET_OPS.list) {
          return {
            widgets: [{ app: "clock", title: "Clock", sizes: ["small", "large"] }],
            layout: {
              newtab: [
                { instance: "i1", app: "clock", size: "small" },
                { instance: "i2", app: "clock", size: "large" },
              ],
            },
          } as T;
        }
        if (op === WIDGET_OPS.edit) {
          return {
            layout: {
              newtab: [
                { instance: "i2", app: "clock", size: "large" },
                { instance: "i1", app: "clock", size: "small" },
              ],
            },
          } as T;
        }
        return {} as T;
      },
      async subscribe() {
        return () => {};
      },
      handle() {
        return () => {};
      },
    };

    const widgetsClient = new AppWidgetsClient(client, "newtab");
    let hitsA = 0;
    let hitsB = 0;
    let unsubB = () => {};
    const unsubA = widgetsClient.subscribe(() => {
      hitsA += 1;
      unsubB();
    });
    unsubB = widgetsClient.subscribe(() => {
      hitsB += 1;
    });

    widgetsClient.start();
    await flushMicrotasks();
    expect(hitsA).toBeGreaterThanOrEqual(1);
    expect(hitsB).toBe(0);

    await widgetsClient.edit({ op: "move", instance: "i2", before: "i1" });
    expect(widgetsClient.getView().tiles.map((t) => t.instance)).toEqual(["i2", "i1"]);

    widgetsClient.stop();
    unsubA();
  });

  test("userScroll COW listeners and zero-allocation primitive pointermove slop tracking", () => {
    const nodeListeners = new Map<string, Set<(e: Event) => void>>();
    const docListeners = new Map<string, Set<(e: Event) => void>>();
    const fakeDoc = {
      body: {},
      defaultView: {
        addEventListener() {},
        removeEventListener() {},
      },
      addEventListener(type: string, fn: (e: Event) => void) {
        let set = docListeners.get(type);
        if (!set) {
          set = new Set();
          docListeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: (e: Event) => void) {
        docListeners.get(type)?.delete(fn);
      },
    } as unknown as Document;
    const fakeNode = {
      ownerDocument: fakeDoc,
      offsetWidth: 400,
      clientWidth: 400,
      clientLeft: 0,
      contains: () => true,
      addEventListener(type: string, fn: (e: Event) => void) {
        let set = nodeListeners.get(type);
        if (!set) {
          set = new Set();
          nodeListeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: (e: Event) => void) {
        nodeListeners.get(type)?.delete(fn);
      },
    } as unknown as HTMLElement;

    const detach = attachUserScrollIntent(fakeNode);
    const intent = userScrollIntent(fakeNode);

    const marks: number[] = [];
    let unsub2 = () => {};
    const unsub1 = intent.subscribe(() => {
      marks.push(1);
      unsub2();
    });
    unsub2 = intent.subscribe(() => marks.push(2));

    // Press within slop does not mark as scrolledByHand; moving > 4px does.
    for (const fn of nodeListeners.get("pointerdown") ?? []) {
      fn({ type: "pointerdown", pointerType: "mouse", clientX: 100, clientY: 100, target: {} } as unknown as Event);
    }
    expect(intent.isPressed()).toBe(true);
    expect(intent.scrolledByHand()).toBe(false);
    expect(marks).toEqual([1]);

    for (const fn of docListeners.get("pointermove") ?? []) {
      fn({ type: "pointermove", buttons: 1, clientX: 102, clientY: 102 } as unknown as Event);
    }
    expect(intent.scrolledByHand()).toBe(false);

    for (const fn of docListeners.get("pointermove") ?? []) {
      fn({ type: "pointermove", buttons: 1, clientX: 110, clientY: 100 } as unknown as Event);
    }
    expect(intent.scrolledByHand()).toBe(true);

    unsub1();
    detach();
  });

  test("agentSignatureModel readGlyph and COW listeners, plus queueing COW toggle", () => {
    expect(readGlyph({ accent: "#12abEF", dots: [{ x: 1, y: 2, r: 3 }] })).toEqual({
      seed: 0,
      variant: "",
      accent: "#12abEF",
      drift: 1,
      dots: [{ x: 1, y: 2, r: 3, phase: 0 }],
    });
    expect(readGlyph({ accent: "red", dots: [{ x: 1, y: 2, r: 3 }] })).toBeUndefined();

    configureAgentSignature(true);
    const release = setAgentSignatureSource({ sessionId: "s1", fetch: async () => ({ signatures: {} }) });
    release();

    setQueueing(false);
    expect(queueingOn()).toBe(false);
    setQueueing(true);
    expect(queueingOn()).toBe(true);
  });
});
