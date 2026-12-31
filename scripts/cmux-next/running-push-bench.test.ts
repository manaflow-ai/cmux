import { describe, expect, test } from "bun:test";

import { type Round, pushedStatus, rank, summary } from "./running-push-bench.ts";

const VM = "vm_aaaaaaaaaaaaaaaaaaaa";

describe("running-push-bench", () => {
  test("reads the status of this machine's state frame only", () => {
    expect(pushedStatus({ v: 1, t: "state", machine: VM, revision: 2, state: { status: "running", awake: true } }, VM)).toBe("running");
    expect(pushedStatus({ v: 1, t: "state", machine: VM, revision: 1, state: { record: { status: "starting" } } }, VM)).toBe("starting");
    expect(pushedStatus({ v: 1, t: "state", machine: VM, revision: 0, state: null }, VM)).toBeNull();
    expect(pushedStatus({ v: 1, t: "state", machine: "vm_other", state: { status: "running" } }, VM)).toBeNull();
    expect(pushedStatus({ v: 1, t: "removed", machine: VM, revision: 3 }, VM)).toBeNull();
  });

  test("ranks by nearest rank", () => {
    expect(rank([], 0.5)).toBeNull();
    expect(rank([3, 1, 2], 0.5)).toBe(2);
    expect(rank(Array.from({ length: 16 }, (_, i) => i + 1), 0.95)).toBe(16);
    expect(rank(Array.from({ length: 20 }, (_, i) => i + 1), 0.95)).toBe(19);
  });

  test("the summary pairs each poll with the push on the same machine and skips incomplete rounds", () => {
    const r = (round: number, poll3: number | null, poll1: number, push: number, error: string | null = null): Round => ({ round, machine: VM, create_ms: 900, poll3_ms: poll3, poll1_ms: poll1, push_ms: push, socket_open_ms: 1000, pushed: [{ status: "running", ms: push }], error });
    const md = summary([r(1, 18_000, 16_400, 16_000), r(2, 21_000, 20_300, 20_000), r(3, null, 9000, 8000, "socket closed 1006")], { backend: "staging", tag: "rpb-x", commit: "abc", concurrency: 2 });
    expect(md).toContain("2 of 3 rounds complete");
    expect(md).toContain("| poll3 - push | 1.00 s | 2.00 s | 2.00 s |");
    expect(md).toContain("| poll1 - push | 0.30 s | 0.40 s | 0.40 s |");
    expect(md).toContain("socket closed 1006");
  });
});
