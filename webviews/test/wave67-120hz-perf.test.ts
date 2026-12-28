import { describe, expect, test } from "bun:test";
import {
  checkRunningLineLoops,
  hasCompleteRunningLineShimmer,
  type RunningLineLoop,
} from "../src/agent-session/acpmux/conversation/runningLineMotion";
import { groupByRepo, shownRepoRows, type RepoFolder } from "../src/agent-session/acpmux/projectRepos";

describe("Wave 67 — O(1) LRU projectRepos search cache & single-pass motion/snapshot helpers", () => {
  test("projectRepos.shownRepoRows: LRU Map cache handles >16 queries and repeat hits with 0 Array.shift / Array.splice", () => {
    const folders: RepoFolder[] = Array.from({ length: 40 }, (_, i) => ({
      id: `/work/project-${i}`,
      label: `project-${i}`,
      repo: { root: `/work/project-${i}`, name: `project-${i}`, branch: "main" },
    }));
    const groups = groupByRepo(folders);
    const emptyExpanded = new Set<string>();

    const origShift = Array.prototype.shift;
    const origSplice = Array.prototype.splice;
    let shifts = 0;
    let splices = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    Array.prototype.splice = function (this: unknown[], start: number, deleteCount?: number, ...items: unknown[]) {
      splices += 1;
      return origSplice.apply(this, [start, deleteCount as number, ...items] as Parameters<typeof origSplice>);
    } as typeof Array.prototype.splice;
    try {
      // Populate past SHOWN_REPO_HISTORY (16) and exercise LRU promotion on repeat hits.
      for (let i = 0; i < 24; i += 1) {
        const res = shownRepoRows(groups, `project-${i}`, emptyExpanded);
        expect(res.length).toBeGreaterThanOrEqual(1);
      }
      const hit1 = shownRepoRows(groups, "project-15", emptyExpanded);
      const hit2 = shownRepoRows(groups, "project-15", emptyExpanded);
      expect(hit1).toBe(hit2);
      // Narrowing from a cached prefix works identically.
      const narrow = shownRepoRows(groups, "project-1 15", emptyExpanded);
      expect(narrow.length).toBe(1);
      expect(narrow[0]!.group.members[0]!.id).toBe("/work/project-15");
      expect(shifts).toBe(0);
      expect(splices).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      Array.prototype.splice = origSplice;
    }
  });

  test("runningLineMotion: checkRunningLineLoops and hasCompleteRunningLineShimmer run with 0 .filter / .map calls", () => {
    const makeEl = (classes: string[], parent: Element | null = null) =>
      ({
        classList: { contains: (cls: string) => classes.includes(cls) },
        parentElement: parent,
      }) as unknown as Element;
    const band = makeEl(["cv-shimmer__band"]);
    const lit = makeEl(["cv-shimmer__lit"], band);
    const loops: RunningLineLoop[] = [
      {
        name: "cmux-cadenced-shimmer-band",
        target: band,
        playState: "running",
        playbackRate: 1,
        currentTime: 100,
        duration: 1_000,
        iterations: 1,
        progress: 0.1,
      },
      {
        name: "cmux-cadenced-shimmer-lit",
        target: lit,
        playState: "running",
        playbackRate: 1,
        currentTime: 100,
        duration: 1_000,
        iterations: 1,
        progress: 0.1,
      },
    ];
    const origFilter = Array.prototype.filter;
    const origMap = Array.prototype.map;
    let calls = 0;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      calls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      calls += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    let check!: ReturnType<typeof checkRunningLineLoops>;
    let complete = false;
    try {
      check = checkRunningLineLoops(loops);
      complete = hasCompleteRunningLineShimmer(check);
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.map = origMap;
    }
    expect(calls).toBe(0);
    expect(complete).toBe(true);
    expect(check.shimmer.length).toBe(2);
    expect(check.unapproved.length).toBe(0);
    expect(check.duplicateTargets.length).toBe(0);
  });
});
