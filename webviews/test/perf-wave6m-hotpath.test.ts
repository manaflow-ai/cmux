import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("perf wave 6M hot-path parity", () => {
  test("store listeners (nowPlaying, deviceChats, recentlyClosed, taskManager, stats) preserve single- and multi-subscriber delivery", async () => {
    const env = setupDom();
    try {
      const [npMod, devMod, closedMod, tmMod, statsMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/newtab/nowPlaying"),
          import("../src/agent-session/acpmux/newtab/deviceChats"),
          import("../src/agent-session/acpmux/newtab/recentlyClosed"),
          import("../src/pages/task-manager/store"),
          import("../src/pages/stats/store"),
        ]),
      );

      npMod.setNowPlaying({ title: "Track", artist: "Artist", playing: true });
      expect(npMod.nowPlaying()?.title).toBe("Track");
      npMod.setNowPlaying(null);
      expect(npMod.nowPlaying()).toBeNull();

      devMod.resetDeviceChatsForTests();
      let devA = 0;
      let devB = 0;
      const stopDevA = devMod.subscribeDeviceChats(() => {
        devA += 1;
      });
      devMod.setDeviceChats([{ key: "k1", harness: "claude", updatedAt: 10 }]);
      expect(devA).toBe(1);
      const stopDevB = devMod.subscribeDeviceChats(() => {
        devB += 1;
      });
      devMod.setDeviceChats([{ key: "k2", harness: "codex", updatedAt: 20 }]);
      expect(devA).toBe(2);
      expect(devB).toBe(1);
      stopDevA();
      stopDevB();
      devMod.resetDeviceChatsForTests();

      closedMod.setRecentlyClosed([{ id: "c1", kind: "agent", title: "Chat", closedAt: 1 }]);
      expect(closedMod.recentlyClosed()).toHaveLength(1);
      closedMod.setRecentlyClosed([]);
      expect(closedMod.recentlyClosed()).toHaveLength(0);

      const tm = new tmMod.TaskManagerStore(null);
      let tmCalls = 0;
      const stopTm = tm.subscribe(() => {
        tmCalls += 1;
      });
      tm.sortBy("cpu");
      expect(tmCalls).toBe(1);
      stopTm();

      const stats = new statsMod.StatsStore(null);
      let statsCalls = 0;
      const stopStats = stats.subscribe(() => {
        statsCalls += 1;
      });
      await stats.start();
      expect(statsCalls).toBe(1);
      expect(stats.getSnapshot().unavailable).toBe(true);
      stopStats();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("runHostCommand and historyPages queueKey/itemSession preserve exact payloads and key formatting", async () => {
    const env = setupDom();
    try {
      const [cmdMod, histMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/harnesses/hostCommand"),
          import("../src/agent-session/acpmux/queue/historyPages"),
        ]),
      );

      const calls: Array<{ method: string; params?: Record<string, unknown> }> = [];
      const result = await cmdMod.runHostCommand(async (method, params) => {
        calls.push({ method, params });
        if (method === "shell.run") return { id: "sh-1" };
        return { output: "ok\n", next: 3, exit: { code: 0 } };
      }, "echo ok");
      expect(result).toBe("done");
      expect(calls[0]).toEqual({ method: "shell.run", params: { command: "echo ok" } });
      expect("cwd" in (calls[0]?.params ?? {})).toBe(false);

      const key = histMod.queueKey(
        [],
        [
          {
            sessionId: "s1",
            status: "waiting",
            pendingPermissions: 1,
            title: "Fix bug",
            pullRequestUrls: ["https://github.com/a/b/pull/1"],
          } as never,
        ],
      );
      expect(key).toContain("s2:s1|1|0|");
      expect(
        histMod.itemSession({ id: "q1", kind: "ask", sessionId: "s1", host: "box-1" } as never, [
          { sessionId: "s1", peer: "box-1" } as never,
        ]),
      ).toBe("s1");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
