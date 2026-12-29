import { describe, expect, test } from "bun:test";
import { acpmuxSendsReady, pageClientLink, sendsHeldForHost } from "../src/agent-session/acpmux/sendWhenReady";
import { statusChipText, statusLine, type ComputerStatus } from "../src/agent-session/acpmux/auto/computerStatus";

describe("Wave 139 120Hz perf optimizations", () => {
  test("sendsHeldForHost COW listeners handle single/multi subscribers and mid-emit unsubscribe", () => {
    let a = 0;
    let b = 0;
    let unsubB: (() => void) | undefined;
    const unsubA = sendsHeldForHost.subscribe(() => {
      a += 1;
      unsubB?.();
    });
    unsubB = sendsHeldForHost.subscribe(() => {
      b += 1;
    });

    const release = sendsHeldForHost.hold();
    expect(sendsHeldForHost.get()).toBe(true);
    expect(a).toBe(1);
    expect(b).toBe(1);

    release();
    expect(sendsHeldForHost.get()).toBe(false);
    expect(a).toBe(2);
    expect(b).toBe(1);

    // No-op paths when waiter sets are empty should not throw or allocate
    pageClientLink.back();
    pageClientLink.ended();
    acpmuxSendsReady();

    unsubA();
  });

  test("computerStatus statusLine and statusChipText avoid split/filter/map allocations", () => {
    const t = ((key: string, vars?: Record<string, unknown>) =>
      vars ? `${key}:${JSON.stringify(vars)}` : key) as Parameters<typeof statusLine>[2];

    const base: ComputerStatus = {
      session_id: "s1",
      home: "this_mac",
      phase: "preparing",
      phase_since_ms: 1000,
      size: { mode: "auto" },
      sleep: { mode: "auto" },
    };
    const prep = statusLine(base, 4000, t);
    expect(prep?.actions).toEqual([]);
    expect(prep?.text).toContain("computer.status.preparing");

    const failed = statusLine(
      { ...base, phase: "move_failed", move: { direction: "to_cloud", cancellable: true, failure: "network_dropped" } },
      4000,
      t,
    );
    expect(failed?.text).toContain(" · ");
    expect(failed?.actions.map((a) => a.id)).toEqual(["retry"]);
    expect(statusChipText(failed!)).toBe("computer.status.moveFailed");
    expect(statusChipText({ text: "Reconnecting", actions: [] })).toBe("Reconnecting");
  });
});
