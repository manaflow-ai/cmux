import { describe, expect, test } from "bun:test";
import { BillingStore, creditBalance } from "../src/pages/chief-usage/billing";
import { ChiefUsageStore } from "../src/pages/chief-usage/store";
import { DebugSettingsStore } from "../src/pages/debug-settings/store";
import { ServerStore } from "../src/pages/server-cards/server/store";
import { AppearanceHistory, diff } from "../src/pages/settings/appearanceHistory";
import type { PageClient } from "../src/pages/shared/pageClient";
import { StatsStore } from "../src/pages/stats/store";
import { TaskManagerStore } from "../src/pages/task-manager/store";

describe("Wave 131 120Hz perf regressions", () => {
  test("ServerStore, StatsStore, ChiefUsageStore, and DebugSettingsStore use COW notifications", async () => {
    const fakeClient = {
      call: async () => ({}),
      subscribe: async () => () => {},
    } as unknown as PageClient;

    const server = new ServerStore(fakeClient);
    let serverCalls = 0;
    const stopServer = server.subscribe(() => {
      serverCalls += 1;
    });
    await server.refresh();
    expect(serverCalls).toBe(1);
    stopServer();

    const stats = new StatsStore(null);
    let statsCalls = 0;
    const stopStats = stats.subscribe(() => {
      statsCalls += 1;
    });
    await stats.start();
    expect(stats.getSnapshot().unavailable).toBe(true);
    expect(statsCalls).toBe(1);
    stopStats();

    const usage = new ChiefUsageStore(null);
    await usage.start();
    expect(usage.getSnapshot().unavailable).toBe(true);

    const debug = new DebugSettingsStore(null);
    expect(debug.getSnapshot().connection).toBe("disconnected");
  });

  test("TaskManagerStore and BillingStore handle snapshots, creditBalance, and COW notifications", async () => {
    const tm = new TaskManagerStore(null);
    let tmCalls = 0;
    let stop2: (() => void) | undefined;
    const stop1 = tm.subscribe(() => {
      tmCalls += 1;
      stop2?.();
    });
    stop2 = tm.subscribe(() => {
      tmCalls += 1;
    });
    tm.replace({ revision: 1, rows: [], total: "0" });
    expect(tmCalls).toBe(2);
    stop1();

    expect(creditBalance({ credits: [{ balance: 10 }, { balance: 25 }] } as never)).toBe(35);
    expect(creditBalance({ credits: { balance: 0 } } as never)).toBeNull();
    const billing = new BillingStore(null);
    await billing.load();
    expect(billing.getSnapshot().unavailable).toBe(true);
    billing.stop();
  });

  test("AppearanceHistory diffs states and emits COW snapshots", () => {
    const before = [{ kind: "setting" as const, key: "a", value: 1, customized: true }];
    const after = [{ kind: "setting" as const, key: "a", value: 2, customized: true }];
    expect(diff(before, after)).toEqual([{ before: before[0]!, after: after[0]! }]);

    const history = new AppearanceHistory();
    let calls = 0;
    const stop = history.subscribe(() => {
      calls += 1;
    });
    expect(history.record({ label: "Change", changes: diff(before, after) })).toBe(true);
    expect(calls).toBe(1);
    expect(history.takeUndo()?.apply).toEqual(before);
    expect(calls).toBe(2);
    stop();
  });
});
