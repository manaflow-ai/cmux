import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { ListedSubagent } from "../src/agent-session/acpmux/backgroundTasks/listedSubagents";
import { LISTED_REFRESH_MS, useListedSubagents } from "../src/agent-session/acpmux/backgroundTasks/useListedSubagents";
import { simulateCpuContention } from "../src/gallery/frame/scripts";
import { ApiStore } from "../src/optchat-inspector/store";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;

function installFakeDom() {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { pretendToBeVisual: true });
  const win = dom.window;
  const doc = win.document;

  let hiddenState = false;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hiddenState ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hiddenState,
  });

  type Entry = { id: number; fn: () => void; ms: number; repeat: boolean };
  let nextId = 1;
  const intervals = new Map<number, Entry>();
  const timeouts = new Map<number, Entry>();

  const fakeSetInterval = (fn: () => void, ms = 0) => {
    const id = nextId++;
    intervals.set(id, { id, fn, ms, repeat: true });
    return id as unknown as ReturnType<typeof setInterval>;
  };
  const fakeClearInterval = (id?: ReturnType<typeof setInterval>) => {
    if (id !== undefined) intervals.delete(id as unknown as number);
  };
  const fakeSetTimeout = (fn: () => void, ms = 0) => {
    const id = nextId++;
    timeouts.set(id, { id, fn, ms, repeat: false });
    return id as unknown as ReturnType<typeof setTimeout>;
  };
  const fakeClearTimeout = (id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) timeouts.delete(id as unknown as number);
  };

  for (const key of [
    "window",
    "document",
    "Node",
    "HTMLElement",
    "Element",
    "MutationObserver",
    "setInterval",
    "clearInterval",
    "setTimeout",
    "clearTimeout",
    "IS_REACT_ACT_ENVIRONMENT",
  ]) {
    saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: win,
    document: doc,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    MutationObserver: win.MutationObserver,
    setInterval: fakeSetInterval,
    clearInterval: fakeClearInterval,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  return {
    doc,
    intervals,
    timeouts,
    setHidden(next: boolean) {
      hiddenState = next;
      doc.dispatchEvent(new win.Event("visibilitychange"));
    },
    async setParkedAttr(parked: boolean) {
      if (parked) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
    },
    tickIntervals() {
      for (const entry of Array.from(intervals.values())) entry.fn();
    },
    tickTimeouts() {
      const due = [...timeouts.values()];
      timeouts.clear();
      for (const entry of due) entry.fn();
    },
  };
}

afterEach(() => {
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

describe("Wave 16 visibility-paused polling timers", () => {
  test("optchat-inspector ApiStore pauses interval to 0 active timers while hidden/parked and catches up on resume", async () => {
    const env = installFakeDom();
    let fetches = 0;
    const store = new ApiStore(async () => {
      fetches += 1;
      return { ok: true, fetches };
    });

    const unsub = store.subscribe("/api/status", () => {}, 2000);
    await Promise.resolve();
    expect(fetches).toBe(1);
    expect(env.intervals.size).toBe(1);

    env.tickIntervals();
    expect(fetches).toBe(2);

    // Hide via Page Visibility: timer clears (0 wakeups/s).
    env.setHidden(true);
    expect(env.intervals.size).toBe(0);
    env.tickIntervals();
    expect(fetches).toBe(2);

    // Return to visible: immediate catch-up fetch + timer re-armed.
    env.setHidden(false);
    expect(fetches).toBe(3);
    expect(env.intervals.size).toBe(1);

    // Park via <html data-cmux-page-hidden>: timer clears (0 wakeups/s).
    await env.setParkedAttr(true);
    expect(env.intervals.size).toBe(0);
    await env.setParkedAttr(false);
    expect(fetches).toBe(4);
    expect(env.intervals.size).toBe(1);

    unsub();
    expect(env.intervals.size).toBe(0);
  });

  test("useListedSubagents cancels 4s polling timer while hidden/parked and refreshes immediately on resume", async () => {
    const env = installFakeDom();
    let reads = 0;
    const read = async () => {
      reads += 1;
      return { running: [], ended: [], endedOmitted: 0, seen: 0 };
    };

    function Probe() {
      useListedSubagents(read, true, "session-1", true);
      return null;
    }

    const host = env.doc.createElement("div");
    env.doc.body.append(host);
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(<Probe />);
      });
      expect(reads).toBe(1);
      expect(env.timeouts.size).toBe(1);

      // Hide tab: pending 4s refresh timer is cleared (0 wakeups/s).
      await act(async () => {
        env.setHidden(true);
      });
      expect(env.timeouts.size).toBe(0);
      env.tickTimeouts();
      expect(reads).toBe(1);

      // Show tab: immediately reads again and re-arms the 4s timer.
      await act(async () => {
        env.setHidden(false);
      });
      expect(reads).toBe(2);
      expect(env.timeouts.size).toBe(1);

      // Park via data-cmux-page-hidden: timer clears again.
      await act(async () => {
        await env.setParkedAttr(true);
      });
      expect(env.timeouts.size).toBe(0);

      // Unpark: refreshes immediately and re-arms.
      await act(async () => {
        await env.setParkedAttr(false);
      });
      expect(reads).toBe(3);
      expect(env.timeouts.size).toBe(1);
    } finally {
      await act(async () => root.unmount());
      host.remove();
    }
    expect(env.timeouts.size).toBe(0);
  });

  test("an open Background tasks panel asks a chat at rest once, not every 4 s", async () => {
    const env = installFakeDom();
    let reads = 0;
    let running: ListedSubagent[] = [];
    const read = async () => {
      reads += 1;
      return { running, ended: [], endedOmitted: 0, seen: 0 };
    };
    function Probe({ working }: { working: boolean }) {
      useListedSubagents(read, true, "session-1", working);
      return null;
    }
    const host = env.doc.createElement("div");
    env.doc.body.append(host);
    const root = createRoot(host);
    const draw = (working: boolean) => act(async () => root.render(<Probe working={working} />));
    // Ten minutes of the panel's own timer.
    const tenMinutes = async () => {
      const before = reads;
      for (let at = 0; at < 600_000; at += LISTED_REFRESH_MS) await act(async () => env.tickTimeouts());
      return reads - before;
    };
    try {
      await draw(false);
      expect(reads).toBe(1);
      expect(await tenMinutes()).toBe(0);

      // A turn starts: read at once, then every 4 s.
      await draw(true);
      expect(reads).toBe(2);
      expect(await tenMinutes()).toBe(150);

      // The turn ended and a subagent still runs: the panel follows it until it ends.
      running = [{ id: "a", parent: null, state: "running", background: true }];
      await draw(false);
      expect(await tenMinutes()).toBe(150);
      running = [];
      expect(await tenMinutes()).toBe(1);
      expect(env.timeouts.size).toBe(0);
    } finally {
      await act(async () => root.unmount());
      host.remove();
    }
  });

  test("simulateCpuContention pauses its 20Hz timer to 0 active intervals while hidden or parked", async () => {
    const env = installFakeDom();
    const stop = simulateCpuContention(2);
    expect(env.intervals.size).toBe(1);

    env.setHidden(true);
    expect(env.intervals.size).toBe(0);

    env.setHidden(false);
    expect(env.intervals.size).toBe(1);

    await env.setParkedAttr(true);
    expect(env.intervals.size).toBe(0);

    await env.setParkedAttr(false);
    expect(env.intervals.size).toBe(1);

    stop();
    expect(env.intervals.size).toBe(0);
  });
});
