import { describe, expect, test } from "bun:test";
import { AcpWireLog } from "../src/agent-session/acpmux/wire";
import { CheckpointClient } from "../src/agent-session/acpmux/checkpoints/client";
import { HarnessSwitch } from "../src/agent-session/acpmux/harnessSwitch";

describe("Wave 112 120Hz perf optimizations", () => {
  test("AcpWireLog: COW listener snapshot, zero-listener fast path, and hoisted secret fields / numeric sort", () => {
    let now = 1000;
    let clock = 0;
    const wire = new AcpWireLog(
      () => now,
      () => clock,
    );

    // Zero-listener fast path records frames and latencies cleanly.
    wire.sent('{"jsonrpc":"2.0","id":1,"method":"_acpmux/device_enroll","params":{}}', "_acpmux/device_enroll", 1);
    clock = 12.5;
    wire.received('{"jsonrpc":"2.0","id":1,"result":{"credential":"secret-token"}}');
    const entries0 = wire.entries();
    expect(entries0.length).toBe(2);
    expect(entries0[1]!.text).toContain("(secret)");
    expect(entries0[1]!.text).not.toContain("secret-token");

    let countA = 0;
    let countB = 0;
    let unsubB: (() => void) | undefined;
    const unsubA = wire.subscribe(() => {
      countA += 1;
      // Unsubscribing B mid-notification does not break COW snapshot iteration.
      if (countA === 1) unsubB?.();
    });
    unsubB = wire.subscribe(() => {
      countB += 1;
    });

    wire.sent('{"jsonrpc":"2.0","id":2,"method":"ping"}', "ping", 2);
    clock = 20;
    wire.received('{"jsonrpc":"2.0","id":2,"result":{}}');
    expect(countA).toBe(2);
    expect(countB).toBe(1);

    const stats = wire.stats();
    expect(stats.latencyP50Ms).toBeDefined();
    expect(stats.latencyMaxMs).toBe(12.5);

    unsubA();
    wire.clear();
    expect(countA).toBe(2);
  });

  test("CheckpointClient: COW listener snapshot notifications and unsubscribe cleanup", () => {
    const client = new CheckpointClient(async () => ({}), {
      async get() {
        return undefined;
      },
      async set() {},
      async delete() {},
    });
    let calls1 = 0;
    let calls2 = 0;
    const unsub1 = client.subscribe(() => {
      calls1 += 1;
    });
    const unsub2 = client.subscribe(() => {
      calls2 += 1;
    });

    client.select({ cwd: "/repo/a" });
    expect(calls1).toBe(1);
    expect(calls2).toBe(1);

    unsub1();
    client.select({ cwd: "/repo/b" });
    expect(calls1).toBe(1);
    expect(calls2).toBe(2);

    unsub2();
    client.select({ cwd: "/repo/c" });
    expect(calls2).toBe(2);
  });

  test("HarnessSwitch: stable empty view singleton and COW listener notifications", () => {
    const sw = new HarnessSwitch();
    const initialView = sw.view();
    expect(initialView).toEqual({});

    let calls = 0;
    const unsub = sw.subscribe(() => {
      calls += 1;
    });

    // Starting and canceling an intent returns to the exact same frozen EMPTY_SWITCH_VIEW reference.
    void sw.switchTo("codex", "/repo");
    expect(calls).toBe(1);
    expect(sw.view().intent?.harness).toBe("codex");
    expect(sw.view().intent?.queued).toEqual([]);

    const emptyQueued = sw.view().intent?.queued;
    sw.cancel();
    expect(sw.view()).toEqual({});
    void sw.switchTo("codex", "/repo/b");
    expect(sw.view().intent?.queued).toBe(emptyQueued);
    sw.cancel();

    unsub();
    const callsAfterUnsub = calls;
    void sw.switchTo("claude", "/repo");
    expect(calls).toBe(callsAfterUnsub);
    sw.cancel();
  });
});
