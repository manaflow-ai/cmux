import { describe, expect, test } from "bun:test";
import { bytesByMethod, keyPaintSpan, pageLoadSpan } from "../src/agent-session/acpmux/perfReporter";
import { chooserRowsScan, withPlaces } from "../src/agent-session/acpmux/projectRepos";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import { clippedBottomOf } from "../src/agent-session/acpmux/conversation/turnFold";

describe("wave 192 120Hz perf parity", () => {
  test("turnFold clippedBottomOf parses 1-, 2-, 3-, and 4-value inset() without regex split", () => {
    const fake = (clipPath: string) => ({ style: { clipPath } }) as unknown as HTMLElement;
    expect(clippedBottomOf(fake(""))).toBe(0);
    expect(clippedBottomOf(fake("none"))).toBe(0);
    expect(clippedBottomOf(fake("inset(14px)"))).toBe(14);
    expect(clippedBottomOf(fake("inset(10px 20px)"))).toBe(10);
    expect(clippedBottomOf(fake("inset(-4096px -4096px 18.5px -4096px)"))).toBe(18.5);
    expect(clippedBottomOf(fake("inset(10px 20px -5px 0px)"))).toBe(0);
    expect(clippedBottomOf(fake("inset(  10px 20px 30px)"))).toBe(20);
  });

  test("projectRepos chooserRowsScan & withPlaces preserve order and identity", () => {
    const projects = [
      { cwd: "/repo/main", label: "main", repo: { root: "/repo", name: "cmux" } },
      { cwd: "/repo/wt-a", label: "wt-a", repo: { root: "/repo", name: "cmux" } },
      { cwd: "/scratch", label: "scratch" },
      { cwd: "/remote/app", label: "app", peer: "box-1", host: "box-1" },
    ];
    const idle = chooserRowsScan(projects, "");
    expect(idle.map((p) => p.cwd)).toEqual(["/repo/main", "/scratch", "/remote/app"]);
    const filtered = chooserRowsScan(projects, "wt-a");
    expect(filtered.map((p) => p.cwd)).toEqual(["/repo/wt-a"]);
    const remoteFiltered = chooserRowsScan(projects, "box-1");
    expect(remoteFiltered.map((p) => p.cwd)).toEqual(["/remote/app"]);

    const placed = ["/repo/main", "/scratch"];
    expect(withPlaces([], placed)).toBe(placed);
    expect(withPlaces([{ cwd: "/repo/main" }], placed)).toBe(placed);
    expect(withPlaces([{ cwd: "/repo/main" }, { cwd: "/new" }], placed)).toEqual(["/repo/main", "/scratch", "/new"]);
  });

  test("perfReporter pageLoadSpan, keyPaintSpan, and bytesByMethod match exact metrics", () => {
    const span = pageLoadSpan({
      page_origin_epoch_ms: 1000,
      first_render_epoch_ms: 1040,
      painted_epoch_ms: 1120,
    });
    expect(span).toBeDefined();
    expect(span!.ms).toBe(120);

    const key = keyPaintSpan(
      [
        { paint: 4, frame: 2, chars: 10 },
        { paint: 16, frame: 8, listener: 1, work: 3, chars: 42 },
        { paint: 8, frame: 4, chars: 20 },
      ],
      8.33,
    );
    expect(key).toBeDefined();
    expect(key!.ms).toBe(16);
    expect(key!.detail?.chars).toBe(42);
    expect(key!.detail?.paintMs).toEqual([4, 16, 8]);

    const bytes = bytesByMethod(
      [
        { seq: 1, kind: "rpc", method: "a", size: 50 },
        { seq: 2, kind: "rpc", method: "b", size: 200 },
        { seq: 3, kind: "rpc", method: "a", size: 100 },
        { seq: 4, kind: "lifecycle", method: "ignored", size: 999 },
      ] as never,
      0,
    );
    expect(bytes).toEqual([
      { label: "b", bytes: 200 },
      { label: "a", bytes: 150 },
    ]);
  });

  test("SubsessionStore handles duplicate-session setTwice and incremental setWhole diffs cleanly", () => {
    const store = new SubsessionStore();
    store.set([
      {
        sessionId: "s1",
        startedBy: "root",
        name: "alpha",
        shortName: "alpha",
        formerNames: ["old-a", "old-b"],
        harness: "codex",
      },
      {
        sessionId: "s1",
        startedBy: "root",
        name: "alpha-2",
        shortName: "alpha-2",
        formerNames: ["old-a"],
        harness: "codex",
      },
      { sessionId: "s2", startedBy: "root", name: "beta", shortName: "beta", harness: "claude" },
    ] as never);
    expect(store.get("s1")?.name).toBe("alpha-2");
    expect(store.get("s2")?.name).toBe("beta");

    store.set([{ sessionId: "s2", startedBy: "root", name: "beta", shortName: "beta", harness: "claude" }] as never);
    expect(store.get("s1")).toBeUndefined();
    expect(store.get("s2")?.name).toBe("beta");
  });
});
