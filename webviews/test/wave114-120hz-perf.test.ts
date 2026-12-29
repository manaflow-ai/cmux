import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  configureSelectionReply,
  selectionReplyPlace,
} from "../src/agent-session/acpmux/conversation/selectionReplyModel";
import { createSessionInfoStore } from "../src/agent-session/acpmux/session-info/sessionInfoState";
import {
  DEFAULT_ORDER,
  resetSectionOrderForTests,
  sectionOrder,
  setSectionOrder,
} from "../src/agent-session/acpmux/session-info/sectionOrder";
import {
  configureThinkingLook,
  DEFAULT_THINKING_LOOK,
  thinkingLook,
} from "../src/agent-session/acpmux/conversation/thinkingLook";
import {
  dismissedRecapKeys,
  recapDismissed,
  rememberRecapDismissed,
  subscribeRecapDismissed,
} from "../src/agent-session/acpmux/conversation/recapDismissed";
import { dismissFailure, isFailureDismissed } from "../src/agent-session/acpmux/conversation/dismissedFailures";
import { AgentProgressStore } from "../src/agent-session/acpmux/subagents/agentProgressSource";

function makeMemoryStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.has(key) ? map.get(key)! : null;
    },
    key(index: number) {
      return [...map.keys()][index] ?? null;
    },
    removeItem(key: string) {
      map.delete(key);
    },
    setItem(key: string, value: string) {
      map.set(key, String(value));
    },
  };
}

describe("Wave 114 120Hz perf optimizations", () => {
  const prevStorageDesc = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

  beforeEach(() => {
    const store = makeMemoryStorage();
    Object.defineProperty(globalThis, "localStorage", {
      value: store,
      configurable: true,
      writable: true,
    });
    resetSectionOrderForTests();
    configureSelectionReply("chip");
    configureThinkingLook(undefined);
  });

  afterEach(() => {
    resetSectionOrderForTests();
    configureSelectionReply("chip");
    configureThinkingLook(undefined);
    if (prevStorageDesc) {
      Object.defineProperty(globalThis, "localStorage", prevStorageDesc);
    }
  });

  test("selectionReplyModel: LOOKS_SET lookup and beside scanBand placement", () => {
    configureSelectionReply("icon");
    configureSelectionReply("invalid-value");
    const place = selectionReplyPlace(
      {
        text: "hello world",
        left: 200,
        top: 100,
        bottom: 120,
        end: { right: 200, top: 100, bottom: 120 },
        column: { left: 40, right: 500 },
      },
      { width: 80, height: 24 },
      { width: 600, height: 400, top: 0 },
      // Block everything directly over, inline, and directly under so beside() runs
      (box) =>
        box.left < 320 && box.top >= 60 && box.bottom <= 160 ? [{ left: 40, top: 60, right: 320, bottom: 160 }] : [],
    );
    expect(place).toBeDefined();
    expect(place!.left).toBeGreaterThanOrEqual(40);
  });

  test("sessionInfoState: COW listeners and hoisted DEFAULT_SECTION_IDS", () => {
    const backing = makeMemoryStorage();
    const store = createSessionInfoStore(() => backing);
    let calls1 = 0;
    let calls2 = 0;
    const unsub1 = store.subscribe(() => {
      calls1 += 1;
    });
    const unsub2 = store.subscribe(() => {
      calls2 += 1;
    });
    store.bind("chat-1");
    store.setOpen(true);
    store.setWidth(400, true);
    expect(store.current().open).toBe(true);
    expect(store.current().width).toBe(400);
    expect(calls1).toBeGreaterThanOrEqual(2);
    expect(calls2).toBe(calls1);

    unsub1();
    const prev1 = calls1;
    store.setSection("usage", true);
    expect(calls1).toBe(prev1);
    expect(calls2).toBe(prev1 + 1);
    unsub2();
  });

  test("sectionOrder: indexed setSectionOrder and EMPTY_ORDER reset", () => {
    const custom = [...DEFAULT_ORDER];
    const last = custom.pop()!;
    custom.splice(1, 0, last);
    setSectionOrder(custom);
    expect(sectionOrder()[1]).toBe(last);
    // Repeat identical order is a no-op
    setSectionOrder(custom);
    expect(sectionOrder()[1]).toBe(last);
  });

  test("thinkingLook: COW listeners and default fallback", () => {
    expect(thinkingLook()).toEqual(DEFAULT_THINKING_LOOK);
    configureThinkingLook({
      "agentPane.display.thinking.shimmer": "continuous",
      "agentPane.display.thinking.shimmerPeriod": 1000,
    });
    expect(thinkingLook().shimmer).toBe("continuous");
    expect(thinkingLook().periodMs).toBe(1000);
  });

  test("recapDismissed & dismissedFailures: COW listener snapshots and direct list serialization", () => {
    let calls = 0;
    const unsub = subscribeRecapDismissed(() => {
      calls += 1;
    });
    rememberRecapDismissed("chat-1:10");
    expect(recapDismissed("chat-1:10")).toBe(true);
    expect(dismissedRecapKeys()).toEqual(["chat-1:10"]);
    expect(calls).toBe(1);
    // Repeat latest key is a no-op
    rememberRecapDismissed("chat-1:10");
    expect(calls).toBe(1);
    unsub();

    dismissFailure("chat-1", "row-9");
    expect(isFailureDismissed("chat-1", "row-9")).toBe(true);
  });

  test("AgentProgressStore: per-id COW listener snapshots and direct takeChangedProgress", () => {
    const store = new AgentProgressStore();
    expect(store.takeChangedProgress()).toEqual({});

    let a1 = 0;
    let a2 = 0;
    const unsub1 = store.subscribe("sub-1", () => {
      a1 += 1;
    });
    const unsub2 = store.subscribe("sub-1", () => {
      a2 += 1;
    });

    store.update([
      {
        id: "sub-1",
        name: "Worker",
        kind: "subagent",
        state: "running",
        tokens: 100,
        toolUses: 2,
      } as never,
    ]);
    expect(a1).toBe(1);
    expect(a2).toBe(1);
    expect(store.takeChangedProgress()).toEqual({
      "sub-1": { tokens: 100, toolUses: 2, agents: undefined },
    });
    expect(store.takeChangedProgress()).toEqual({});

    unsub1();
    store.updateProgress("sub-1", { tokens: 200, toolUses: 3 });
    expect(a1).toBe(1);
    expect(a2).toBe(2);

    // __proto__ agent ID is preserved as an own property in takeChangedProgress().
    store.update([
      {
        id: "__proto__",
        name: "ProtoWorker",
        kind: "subagent",
        state: "running",
        tokens: 42,
        toolUses: 1,
      } as never,
    ]);
    const protoChanged = store.takeChangedProgress();
    expect(Object.hasOwn(protoChanged, "__proto__")).toBe(true);
    expect(protoChanged["__proto__"]).toEqual({ tokens: 42, toolUses: 1, agents: undefined });

    store.remove("sub-1");
    expect(a2).toBe(3);
    unsub2();
  });
});
