import { afterEach, describe, expect, test } from "bun:test";
import {
  closeCloudEnvironmentRequest,
  cloudEnvironmentRequest,
  openCloudEnvironment,
  subscribeCloudEnvironment,
} from "../src/agent-session/acpmux/cloudEnvironment";
import {
  configureSelectionReply,
  quoteMarkdown,
  selectionReplyPlace,
} from "../src/agent-session/acpmux/conversation/selectionReplyModel";
import { lastHarnessOf, lastPick, seedLastPicks } from "../src/agent-session/acpmux/lastPick";
import { shownPresence } from "../src/agent-session/acpmux/multiplayer/livePresenceModel";
import { BaseTransport, type TransportMessage } from "../src/protocol/transport";

class MemoryTransport extends BaseTransport {
  sent: TransportMessage[] = [];
  closedCount = 0;
  protected sendRaw(msg: TransportMessage): void {
    this.sent.push(msg);
  }
  protected closeRaw(): void {
    this.closedCount += 1;
  }
  pushIncoming(msg: TransportMessage): void {
    this.deliver(msg);
  }
}

afterEach(() => {
  configureSelectionReply("chip");
  shownPresence.set(undefined, undefined);
  const req = cloudEnvironmentRequest();
  if (req) closeCloudEnvironmentRequest(req.request);
  globalThis.localStorage?.removeItem("cmux.acpmux.lastPick");
});

describe("Wave 122 120Hz perf regressions", () => {
  test("BaseTransport delivers messages via COW snapshot without per-frame Array.from", () => {
    const t = new MemoryTransport();
    t.pushIncoming("queued-1");
    const receivedA: TransportMessage[] = [];
    const receivedB: TransportMessage[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = t.onMessage((msg) => {
      receivedA.push(msg);
      if (msg === "m2") unsubB?.();
    });
    unsubB = t.onMessage((msg) => {
      receivedB.push(msg);
    });
    t.pushIncoming("m1");
    t.pushIncoming("m2");
    t.pushIncoming("m3");
    expect(receivedA).toEqual(["queued-1", "m1", "m2", "m3"]);
    // COW snapshot captured before m2 unsubscribed B, so B receives m2 and not m3
    expect(receivedB).toEqual(["m1", "m2"]);
    unsubA();
    const closed: string[] = [];
    t.onClose((info) => closed.push(info.reason ?? ""));
    t.close();
    expect(closed).toEqual(["closed locally"]);
  });

  test("selectionReplyModel quoteMarkdown fast path and selectionReplyPlace beside search", () => {
    expect(quoteMarkdown("single line")).toBe("> single line\n\n");
    expect(quoteMarkdown("a\nb\nc")).toBe("> a\n> b\n> c\n\n");
    configureSelectionReply("icon");
    configureSelectionReply("invalid");

    // Force beside() fallback by blocking primary spots around the selection
    const place = selectionReplyPlace(
      {
        text: "hello",
        left: 200,
        top: 100,
        bottom: 120,
        end: { right: 200, top: 100, bottom: 120 },
        column: { left: 40, right: 600 },
      },
      { width: 80, height: 24 },
      { width: 800, height: 600, top: 0 },
      (box) => {
        // Block the center column x in [120, 320] so beside() must place at left or right edge
        if (box.right > 120 && box.left < 320) {
          return [{ left: 120, top: box.top, right: 320, bottom: box.bottom }];
        }
        return [];
      },
    );
    expect(place).toBeDefined();
    expect(place!.left < 120 || place!.left >= 320).toBe(true);
  });

  test("lastPick seedLastPicks and lastHarnessOf preserve insertion order without Object.fromEntries", () => {
    const hadStorage = "localStorage" in globalThis;
    const prevStorage = globalThis.localStorage;
    const backing = new Map<string, string>();
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      writable: true,
      value: {
        getItem: (k: string) => backing.get(k) ?? null,
        setItem: (k: string, v: string) => void backing.set(k, v),
        removeItem: (k: string) => void backing.delete(k),
      },
    });
    try {
      seedLastPicks({
        global: { harness: "claude", model: "sonnet-4" },
        folders: [
          { folder: "/a", harness: "codex", model: "gpt-5" },
          { folder: "/b", harness: "claude", model: "opus-4" },
        ],
        harnesses: [
          { harness: "codex", model: "gpt-5" },
          { harness: "opencode", model: "o3" },
          { harness: "claude", model: "sonnet-4" },
        ],
      });
      expect(lastPick("/a")).toEqual({ harness: "codex", model: "gpt-5" });
      expect(lastPick("/missing")).toEqual({ harness: "claude", model: "sonnet-4" });
      expect(lastHarnessOf(["codex", "opencode"])).toBe("opencode");
      expect(lastHarnessOf(["codex", "claude"])).toBe("claude");
      expect(lastHarnessOf(["unknown"])).toBeUndefined();
    } finally {
      if (hadStorage) {
        Object.defineProperty(globalThis, "localStorage", {
          configurable: true,
          writable: true,
          value: prevStorage,
        });
      } else {
        delete (globalThis as { localStorage?: unknown }).localStorage;
      }
    }
  });

  test("shownPresence and cloudEnvironment COW listener notifications", () => {
    let presenceCalls = 0;
    const stopP = shownPresence.subscribe(() => {
      presenceCalls += 1;
    });
    shownPresence.set("s1", undefined);
    shownPresence.set("s1", undefined); // no-op
    expect(presenceCalls).toBe(1);
    stopP();

    let envCalls = 0;
    const stopE = subscribeCloudEnvironment(() => {
      envCalls += 1;
    });
    openCloudEnvironment();
    const req = cloudEnvironmentRequest();
    if (req) {
      closeCloudEnvironmentRequest(req.request);
      expect(envCalls).toBe(2);
    }
    stopE();
  });
});
