import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { cloudStartKeys } from "../src/agent-session/acpmux/cloudRun";
import { inkOf } from "../src/agent-session/acpmux/newtab/faviconInk";
import { forgetAppCloudPickForTests, rememberCloudPick } from "../src/agent-session/acpmux/newtab/startedProject";
import { SubagentFold } from "../src/agent-session/acpmux/subagents/subagentFold";
import { transcriptSummaryVersion } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import { storedTableWidths } from "../src/pages/markdown/tables";
import { startSwapRestore, SWAP_HANDOFF_KEY, SWAP_RESTORING_ATTRIBUTE } from "../src/pages/shared/swapHandoff";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

function makeCountingStorage(): { store: Storage; sets: number; removes: number } {
  const map = new Map<string, string>();
  const box = { sets: 0, removes: 0 };
  const store: Storage = {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.get(key) ?? null;
    },
    key(index: number) {
      return Array.from(map.keys())[index] ?? null;
    },
    removeItem(key: string) {
      box.removes += 1;
      map.delete(key);
    },
    setItem(key: string, value: string) {
      box.sets += 1;
      map.set(key, String(value));
    },
  };
  return {
    store,
    get sets() {
      return box.sets;
    },
    get removes() {
      return box.removes;
    },
  };
}

const origLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

afterEach(() => {
  forgetAppCloudPickForTests();
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("swapHandoff parked-tab awareness", () => {
  test("does not set SWAP_RESTORING_ATTRIBUTE while data-cmux-page-hidden is set", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const doc = dom.window.document;
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    dom.window.sessionStorage.setItem(
      SWAP_HANDOFF_KEY,
      JSON.stringify({
        at: Date.now(),
        url: "http://localhost/",
        scrollers: [],
        fields: [],
        landmarks: [],
        focus: null,
        kept: {},
      }),
    );

    startSwapRestore(doc);
    expect(doc.documentElement.hasAttribute(SWAP_RESTORING_ATTRIBUTE)).toBe(false);
  });
});

describe("faviconInk single-pass inkOf", () => {
  test("classifies solid dark, solid light, and dark-tile icons accurately", () => {
    const solid = (r: number, g: number, b: number) => {
      const px = new Uint8ClampedArray(16 * 4);
      for (let i = 0; i < 16; i += 1) {
        px[i * 4] = r;
        px[i * 4 + 1] = g;
        px[i * 4 + 2] = b;
        px[i * 4 + 3] = 255;
      }
      return px;
    };
    expect(inkOf(solid(10, 10, 10))).toBe("dark");
    expect(inkOf(solid(245, 245, 245))).toBe("light");

    const tile = solid(12, 12, 12);
    for (let i = 0; i < 2; i += 1) {
      tile[i * 4] = 255;
      tile[i * 4 + 1] = 255;
      tile[i * 4 + 2] = 255;
    }
    expect(inkOf(tile)).toBe("dark-tile");
  });
});

describe("SubagentFold scalar toolSummaryKey", () => {
  test("distinguishes delimiter-bearing tool metadata updates cleanly", () => {
    const fold = new SubagentFold();
    fold.chat = "parent";
    let seq = 0;
    const feed = (update: Record<string, unknown>) => {
      seq += 1;
      const msg = { method: "session/update", params: { update, _meta: { acpmux: { subagent: "helper" } } } };
      return fold.reduce({ seq, at: seq * 1000, msg }, update);
    };

    expect(feed({ sessionUpdate: "tool_call", toolCallId: "t1", title: "a,b", name: "Bash", command: "ls" })).toBe(
      true,
    );
    const rev1 = transcriptSummaryVersion(fold.views().helper!);
    expect(
      feed({ sessionUpdate: "tool_call_update", toolCallId: "t1", title: "a,b", name: "Bash", command: "ls" }),
    ).toBe(true);
    expect(transcriptSummaryVersion(fold.views().helper!)).toBe(rev1);

    // Distinct comma split across title/name must produce a different key and bump summary revision
    expect(
      feed({ sessionUpdate: "tool_call_update", toolCallId: "t1", title: "a", name: "b,Bash", command: "ls" }),
    ).toBe(true);
    expect(transcriptSummaryVersion(fold.views().helper!)).not.toBe(rev1);
  });
});

describe("live localStorage write/remove-skip for startedProject, cloudRun, and markdown tables", () => {
  test("rememberCloudPick skips redundant setItem writes and recovers after clear()", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    rememberCloudPick("github:org/repo");
    expect(mock.sets).toBe(1);
    rememberCloudPick("github:org/repo");
    expect(mock.sets).toBe(1);

    mock.store.clear();
    rememberCloudPick("github:org/repo");
    expect(mock.sets).toBe(2);
  });

  test("cloudStartKeys skips identical writes on repeated keyFor lookups", () => {
    const mock = makeCountingStorage();
    let seq = 0;
    const keys = cloudStartKeys(
      mock.store,
      () => 1_000,
      () => `k-${++seq}`,
    );
    const start = { task: "hello", cwd: "/repo", harness: "codex" };

    const first = keys.keyFor(start);
    expect(mock.sets).toBe(1);
    const second = keys.keyFor(start);
    expect(second).toBe(first);
    expect(mock.sets).toBe(1);

    mock.store.clear();
    expect(keys.keyFor(start)).toBe(first);
    expect(mock.sets).toBe(2);
  });

  test("storedTableWidths skips unchanged saves and redundant removes", () => {
    const mock = makeCountingStorage();
    const widths = storedTableWidths(() => "/doc.md", mock.store);
    widths.set(0, "h1", [120, 240], ["h1"]);
    expect(mock.sets).toBe(1);
    widths.set(0, "h1", [120, 240], ["h1"]);
    expect(mock.sets).toBe(1);

    mock.store.clear();
    widths.set(0, "h1", [120, 240], ["h1"]);
    expect(mock.sets).toBe(2);

    widths.clear();
    expect(mock.removes).toBe(1);
    widths.clear();
    expect(mock.removes).toBe(1);
  });
});
