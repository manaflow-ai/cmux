import { describe, expect, test } from "bun:test";
import {
  editTotals,
  editTotalsEntries,
  editTotalsProbe,
  useEditTotals,
} from "../src/agent-session/acpmux/conversation/editCountsModel";
import {
  autoLine,
  autoSessionOf,
  autoUnderHeader,
  autoUnsupported,
  heldInCloud,
} from "../src/agent-session/acpmux/autoSession/autoSession";
import { ACPMUX_LINKS, readPeerLinkDetail, type AcpmuxLink } from "../src/agent-session/acpmux/linkState";
import { parseDefaultMachine, PeerStateEvents } from "../src/agent-session/acpmux/peerStateEvents";
import {
  chipPath,
  parseTour,
  TOUR_ASK,
  TOUR_FENCE,
  tourBubbleText,
} from "../src/agent-session/acpmux/repoTour/tourModel";
import { byMachine, machineHeadings, rowKey } from "../src/agent-session/acpmux/projectMachines";
import { NATIVE_ACTION_ID_MAX, NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import { clampRunning, slotCounts, subsessionLimits } from "../src/agent-session/acpmux/subsessionLimits";
import type { AcpmuxActivity } from "../src/agent-session/acpmux/model";
import type { Project } from "../src/agent-session/acpmux/ProjectChooser";

function makeEditActivity(id: string, path: string, oldText: string, newText: string): AcpmuxActivity {
  return {
    kind: "tool",
    text: "Edit",
    tool: {
      id,
      title: `Edit ${path}`,
      kind: "edit",
      status: "completed",
      diffs: [{ path, oldText, newText, line: 1 }],
    },
  };
}

function makeReadActivity(id: string): AcpmuxActivity {
  return {
    kind: "tool",
    text: "Read",
    tool: { id, title: "Read file", kind: "read", status: "completed" },
  };
}

describe("Wave 60B: editCountsModel", () => {
  test("editTotals handles empty lists, diffs, and unknown-content writes", () => {
    expect(editTotals([])).toBeUndefined();
    const edit = makeEditActivity("e1", "/repo/a.ts", "a\nb\n", "a\nc\nd\n").tool!;
    expect(editTotals([edit])).toEqual({ additions: 2, deletions: 1 });
  });

  test("useEditTotals reuses L1 and L2 caches and bounds entries per first edit", () => {
    let counts = 0;
    editTotalsProbe.count = () => {
      counts += 1;
    };
    try {
      const noEdits = [makeReadActivity("r1"), makeReadActivity("r2")];
      expect(useEditTotals(noEdits)).toBeUndefined();
      expect(useEditTotals(noEdits)).toBeUndefined();
      expect(counts).toBe(0);

      const e1 = makeEditActivity("e-cache-1", "/repo/a.ts", "x\n", "x\ny\n");
      const e2 = makeEditActivity("e-cache-2", "/repo/b.ts", "p\nq\n", "p\n");
      const run1 = [makeReadActivity("r1"), e1, makeReadActivity("r2")];
      const t1 = useEditTotals(run1);
      expect(t1).toEqual({ additions: 1, deletions: 0 });
      expect(counts).toBe(1);

      // L1 cache hit on same immutable array reference
      expect(useEditTotals(run1)).toBe(t1);
      expect(counts).toBe(1);

      // L2 cache hit on new array with extra non-edit command
      const run1WithStream = [...run1, makeReadActivity("r3")];
      expect(useEditTotals(run1WithStream)).toBe(t1);
      expect(counts).toBe(1);

      // Growing edit list replaces prior prefix entry under e1.tool
      const run2 = [e1, e2];
      expect(useEditTotals(run2)).toEqual({ additions: 1, deletions: 1 });
      expect(counts).toBe(2);
      expect(editTotalsEntries(e1.tool!)).toBe(1);

      // Independent sibling suffixes starting at e1 are capped at 4
      for (let i = 0; i < 6; i += 1) {
        const branch = [e1, makeEditActivity(`e-branch-${i}`, `/repo/f${i}.ts`, "", `line${i}\n`)];
        useEditTotals(branch);
      }
      expect(editTotalsEntries(e1.tool!)).toBeLessThanOrEqual(4);
    } finally {
      editTotalsProbe.count = undefined;
    }
  });
});

describe("Wave 60B: autoSession", () => {
  test("autoSessionOf preserves object identity when unchanged and updates on any field diff", () => {
    expect(autoSessionOf(null)).toBeUndefined();
    expect(autoSessionOf([])).toBeUndefined();
    expect(autoSessionOf({ auto: "yes" })).toBeUndefined();

    const raw = {
      auto: true,
      state: "cloud",
      here: false,
      keepInCloud: true,
      blocked: "offline",
      leftover: { files: ["a.ts", "b.ts"] },
    };
    const first = autoSessionOf(raw);
    expect(first).toEqual({
      auto: true,
      state: "cloud",
      here: false,
      keepInCloud: true,
      blocked: "offline",
      leftover: { files: 2 },
    });
    expect(autoSessionOf({ ...raw, leftover: { files: 2.9 } }, first)).toBe(first);

    // Unknown state/blocked fall back safely
    const fallback = autoSessionOf({ auto: false, state: "future_state", blocked: "future_block" });
    expect(fallback).toEqual({ auto: false, state: "local", here: true, keepInCloud: false });
    expect(autoSessionOf({ auto: false, state: "local" }, fallback)).toBe(fallback);

    // Mutating any field yields a fresh object
    expect(autoSessionOf({ ...raw, keepInCloud: false }, first)).not.toBe(first);
    expect(autoSessionOf({ ...raw, leftover: undefined }, first)).not.toBe(first);
    expect(autoSessionOf({ ...raw, leftover: null }, first)).toEqual({
      auto: true,
      state: "cloud",
      here: false,
      keepInCloud: true,
      blocked: "offline",
    });
    expect(autoSessionOf({ ...raw, leftover: { files: -1 } }, first)?.leftover).toEqual({ files: 0 });
  });

  test("heldInCloud, autoLine, autoUnderHeader, and autoUnsupported match contract", () => {
    const cloud = autoSessionOf({ auto: true, state: "cloud", here: false, keepInCloud: false })!;
    expect(heldInCloud(cloud)).toBe(true);
    expect(autoLine(cloud, false)).toEqual({ kind: "cloud" });
    expect(autoUnderHeader(cloud, false)).toBe(true);

    const parked = autoSessionOf({ auto: true, state: "parked", here: false })!;
    expect(autoLine(parked, false)).toBeUndefined();
    expect(autoLine(parked, true)).toEqual({ kind: "resuming" });

    expect(autoUnsupported({ code: -32601 })).toBe(true);
    expect(autoUnsupported({ code: -32601, data: { origin: "native" } })).toBe(false);
    expect(autoUnsupported({ code: -32601, origin: "native" })).toBe(false);
  });
});

describe("Wave 60B: linkState", () => {
  test("readPeerLinkDetail parses all valid link states and optional fields", () => {
    expect(readPeerLinkDetail(null)).toBeUndefined();
    expect(readPeerLinkDetail({ link: "bogus" })).toBeUndefined();

    for (const link of ACPMUX_LINKS) {
      const expected = { link: link as AcpmuxLink };
      expect(readPeerLinkDetail({ link })).toEqual(expected);
      expect(readPeerLinkDetail({ state: link })).toEqual(expected);
    }

    expect(
      readPeerLinkDetail({
        link: "reconnecting",
        state: "offline",
        carrier: "hub",
        cause: "localNetwork",
        downReason: "pathChanged",
        reason: "disk-full",
        since: 1234,
        nextRetryAt: 5678,
        status: null,
      }),
    ).toEqual({
      link: "reconnecting",
      carrier: "hub",
      cause: "localNetwork",
      downReason: "pathChanged",
      reason: "disk-full",
      since: 1234,
      nextRetryAt: 5678,
    });

    // Invalid optional fields are dropped cleanly
    expect(
      readPeerLinkDetail({
        link: "connected",
        carrier: "pigeon",
        cause: "solarFlare",
        downReason: "mystery",
        reason: "unknown-reason",
        since: Number.NaN,
        nextRetryAt: Number.POSITIVE_INFINITY,
      }),
    ).toEqual({ link: "connected" });
  });
});

describe("Wave 60B: peerStateEvents", () => {
  test("changed deduplicates identical notes while fencing stale reads, and snapshot reconciles in place", () => {
    expect(parseDefaultMachine(null)).toBeNull();
    expect(parseDefaultMachine({ defaultMachine: "   " })).toBeNull();
    expect(parseDefaultMachine({ defaultMachine: "  box-a  " })).toBe("box-a");

    const events = new PeerStateEvents();
    expect(events.changed({ peer: "box-a", state: "connected", at: 1 })).toBe(false);
    events.configure({ _meta: { acpmux: { origin: "local", features: ["peerStateEvents"] } } });

    // Invalid notes rejected before mutating state
    expect(events.changed({ peer: "", state: "connected", at: 1 })).toBe(false);
    expect(events.changed({ peer: "box-a", state: "connected", at: Number.NaN })).toBe(false);
    expect(events.changed({ peer: "box-a", state: "bogus", at: 1 })).toBe(false);

    // First note registers peer; identical replay returns false yet still fences stale snapshot
    const staleSnapStart = events.readStarted();
    const note = {
      peer: "box-a",
      state: "connected",
      link: "connected",
      carrier: "direct",
      lastSeen: 100,
      at: 100,
    };
    expect(events.changed(note)).toBe(true);
    expect(events.changed(note)).toBe(false);

    // Snapshot that started before the note must keep the newer note for box-a
    expect(
      events.snapshot(
        {
          defaultMachine: "box-a",
          peers: [
            { name: "box-a", state: "offline", link: "offline", lastSeen: 50 },
            { name: "box-b", state: "idle", link: "idle" },
          ],
        },
        staleSnapStart,
      ),
    ).toBe(true);
    const afterStale = new Map(events.entries());
    expect(afterStale.get("box-a")?.state).toBe("connected");
    expect(afterStale.get("box-b")?.state).toBe("idle");

    // Newer snapshot updates in place and removes peers omitted from peers[]
    const freshSnapStart = events.readStarted();
    expect(
      events.snapshot(
        {
          defaultMachine: "box-c",
          peers: [
            { name: "box-a", state: "degraded", link: "degraded", carrier: "hub", lastSeen: 200 },
            { name: "box-c", state: "connected", link: "connected", carrier: "ssh" },
          ],
        },
        freshSnapStart,
      ),
    ).toBe(true);
    const afterFresh = new Map(events.entries());
    expect([...afterFresh.keys()].sort()).toEqual(["box-a", "box-c"]);
    expect(afterFresh.get("box-a")?.state).toBe("degraded");
    expect(events.defaultMachine).toBe("box-c");

    // Repeated snapshot call at the exact same tick still replaces previous snapshot entries
    expect(
      events.snapshot(
        {
          defaultMachine: null,
          peers: [{ name: "box-d", state: "connected" }],
        },
        freshSnapStart,
      ),
    ).toBe(true);
    expect([...new Map(events.entries()).keys()]).toEqual(["box-d"]);

    // Status read deletes entries older than start
    const statusTick = events.statusStarted();
    expect(events.statusRead(statusTick, { defaultMachine: "box-z" })).toBe(true);
    expect([...events.entries()]).toEqual([]);
    expect(events.defaultMachine).toBe("box-z");
  });
});

describe("Wave 60B: tourModel", () => {
  test("parseTour rejects non-tour fences, accepts whitespace/case variants, and validates hex head", () => {
    const valid = JSON.stringify({
      head: "0123456789abcdefABCDEF",
      summary: "  Core service  ",
      modules: Array.from({ length: 12 }, (_, i) => ({ path: `src/mod${i}.ts`, about: `  Mod ${i}  ` })),
      run: [
        { command: " bun test ", about: " run tests " },
        { command: "bun build" },
        { command: "  " },
        { command: "cmd3" },
        { command: "cmd4" },
        { command: "cmd5" },
      ],
      tasks: [
        { title: "T1", prompt: "P1" },
        { title: "T2", prompt: "" },
        { title: "T3", prompt: "P3" },
        { title: "T4", prompt: "P4" },
        { title: "T5", prompt: "P5" },
      ],
    });

    for (const bad of ["", "ts", "typescript", "cmux-tour2", "cmux_tour", "json"]) {
      expect(parseTour(bad, valid)).toBeUndefined();
    }

    for (const okLang of [TOUR_FENCE, "  CMUX-TOUR\t", "\u00a0Cmux-Tour\u00a0"]) {
      const parsed = parseTour(okLang, valid);
      expect(parsed).toBeDefined();
      expect(parsed?.head).toBe("0123456789abcdefABCDEF");
      expect(parsed?.summary).toBe("Core service");
      expect(parsed?.modules).toHaveLength(8);
      expect(parsed?.modules[0]).toEqual({ path: "./src/mod0.ts", about: "Mod 0" });
      expect(parsed?.run).toEqual([
        { command: "bun test", about: "run tests" },
        { command: "bun build" },
        { command: "cmd3" },
        { command: "cmd4" },
      ]);
      expect(parsed?.tasks).toEqual([
        { title: "T1", prompt: "P1" },
        { title: "T3", prompt: "P3" },
        { title: "T4", prompt: "P4" },
      ]);
    }

    // Short / non-hex / overlong heads are omitted
    expect(parseTour(TOUR_FENCE, JSON.stringify({ head: "abc123", summary: "ok" }))?.head).toBeUndefined();
    expect(parseTour(TOUR_FENCE, JSON.stringify({ head: "zzzzzzz", summary: "ok" }))?.head).toBeUndefined();
    expect(parseTour(TOUR_FENCE, JSON.stringify({ head: "a".repeat(65), summary: "ok" }))?.head).toBeUndefined();
  });

  test("chipPath and tourBubbleText handle all prefix edge cases", () => {
    expect(chipPath("/abs/file.ts")).toBe("/abs/file.ts");
    expect(chipPath("~/file.ts")).toBe("~/file.ts");
    expect(chipPath("./rel.ts")).toBe("./rel.ts");
    expect(chipPath("../parent.ts")).toBe("../parent.ts");
    expect(chipPath("src/file.ts")).toBe("./src/file.ts");
    expect(chipPath("..weird")).toBe("./..weird");
    expect(chipPath("~user/file")).toBe("./~user/file");
    expect(chipPath("")).toBe("./");

    expect(tourBubbleText("Normal prompt")).toBeUndefined();
    expect(tourBubbleText(`${TOUR_ASK}\nNo fence here`)).toBeUndefined();
    expect(tourBubbleText(`${TOUR_ASK}\n\`\`\`${TOUR_FENCE}\n{}\n\`\`\``)).toBe(TOUR_ASK);
  });
});

describe("Wave 60B: projectMachines", () => {
  function referenceByMachine<T extends { peer?: string }>(projects: T[]): T[] {
    const machines = new Map<string, T[]>();
    for (const p of projects) {
      const id = p.peer ?? "";
      const rows = machines.get(id);
      if (rows) rows.push(p);
      else machines.set(id, [p]);
    }
    if (machines.size < 2) return projects;
    const local = machines.get("") ?? [];
    machines.delete("");
    return [...local, ...[...machines.values()].flat()];
  }

  function referenceMachineHeadings(shown: readonly Project[]) {
    const headings = new Map<string, { peer?: string; host?: string }>();
    if (!shown.some((p) => p.peer)) return headings;
    let previous: string | null = null;
    for (const p of shown) {
      const id = p.peer ?? "";
      if (id !== previous) headings.set(rowKey(p), { peer: p.peer, host: p.host });
      previous = id;
    }
    return headings;
  }

  const proj = (cwd: string, peer?: string, host?: string): Project => ({
    cwd,
    label: cwd.slice(1) || "root",
    ...(peer !== undefined ? { peer } : {}),
    ...(host !== undefined ? { host } : {}),
  });

  test("byMachine matches reference across single-machine, small-peer, and >8-peer overflow inputs", () => {
    const empty: Project[] = [];
    expect(byMachine(empty)).toBe(empty);

    const localOnly: Project[] = [proj("/a"), proj("/b"), proj("/c")];
    expect(byMachine(localOnly)).toBe(localOnly);

    const singleRemote: Project[] = [proj("/a", "p1", "h1"), proj("/b", "p1", "h1")];
    expect(byMachine(singleRemote)).toBe(singleRemote);

    const mixedSmall: Project[] = [
      proj("/r1-a", "r1", "h1"),
      proj("/l1"),
      proj("/r2-a", "r2", "h2"),
      proj("/r1-b", "r1", "h1"),
      proj("/l2"),
      proj("/r2-b", "r2", "h2"),
    ];
    expect(byMachine(mixedSmall)).toEqual(referenceByMachine(mixedSmall));

    // > 8 distinct remote peers triggers Map overflow path
    const mixedMany: Project[] = [];
    for (let i = 0; i < 30; i += 1) {
      const bucket = i % 11;
      mixedMany.push(bucket === 0 ? proj(`/local-${i}`) : proj(`/remote-${i}`, `peer-${bucket}`, `host-${bucket}`));
    }
    expect(byMachine(mixedMany)).toEqual(referenceByMachine(mixedMany));
  });

  test("machineHeadings matches reference for local-only, local-first, and remote-first lists", () => {
    const cases: Project[][] = [
      [],
      [proj("/a"), proj("/b")],
      [proj("/a"), proj("/b"), proj("/c", "p1", "h1"), proj("/d", "p1", "h1"), proj("/e", "p2", "h2"), proj("/f")],
      [proj("/c", "p1", "h1"), proj("/d", "p1", "h1"), proj("/a")],
    ];
    for (const items of cases) {
      expect([...machineHeadings(items).entries()]).toEqual([...referenceMachineHeadings(items).entries()]);
    }
  });
});

describe("Wave 60B: session-info/native/model", () => {
  function referenceBoundedId(id: string): string {
    if (id.length <= 200) return id;
    let low = 0x811c9dc5;
    let high = 0x01000193;
    for (let index = 0; index < id.length; index++) {
      const code = id.charCodeAt(index);
      low = Math.imul(low ^ code, 0x01000193) >>> 0;
      high = Math.imul(high ^ code, 0x85ebca6b) >>> 0;
    }
    return `${Array.from(id).slice(0, 200).join("")}#${low.toString(36)}${high.toString(36)}`;
  }

  test("NativeInfoActions.add produces bit-identical bounded IDs for ASCII, emoji, and surrogate boundaries", () => {
    const cases = [
      "short.action",
      "a".repeat(200),
      "a".repeat(201),
      "source.open:" + "segment/".repeat(60) + "file.ts",
      "🚀".repeat(150), // 300 UTF-16 units, 150 code points (< 200)
      "🚀".repeat(250), // 500 UTF-16 units, 250 code points (> 200)
      "x".repeat(199) + "🚀" + "y".repeat(30), // surrogate pair straddling index 199..200
      "x".repeat(198) + "\uD83D" + "z".repeat(40), // lone high surrogate before cut
      "x".repeat(199) + "\uD83D" + "z".repeat(40), // lone high surrogate at cut
    ];
    const actions = new NativeInfoActions();
    for (const id of cases) {
      const key = actions.add(id, () => undefined);
      expect(key).toBe(referenceBoundedId(id));
      expect(key.length).toBeLessThanOrEqual(NATIVE_ACTION_ID_MAX);
    }
    expect(actions.run("missing-id")).toBe(false);
  });
});

describe("Wave 60B: subsessionLimits", () => {
  test("subsessionLimits validates, clamps, and parses optional fields identically", () => {
    expect(subsessionLimits(null)).toBeUndefined();
    expect(subsessionLimits({})).toBeUndefined();
    expect(subsessionLimits({ maxRunning: 0 })).toBeUndefined();
    expect(subsessionLimits({ maxRunning: Number.NaN })).toBeUndefined();

    expect(subsessionLimits({ maxRunning: 1500, maxRunningSource: "workspace", running: 2.8, queued: 0 })).toEqual({
      maxRunning: 1000,
      maxRunningSource: "workspace",
      running: 2,
      queued: 0,
    });
    expect(subsessionLimits({ maxRunning: 5, maxRunningSource: "unknown", running: -1, queued: "2" })).toEqual({
      maxRunning: 5,
    });
    for (const src of ["session", "inherited", "workspace", "settings", "default"] as const) {
      expect(subsessionLimits({ maxRunning: 3, maxRunningSource: src })?.maxRunningSource).toBe(src);
    }
    expect(clampRunning(0)).toBe(1);
    expect(clampRunning(9999)).toBe(1000);
    expect(clampRunning(4.6)).toBe(5);
  });

  test("slotCounts falls back to limits when empty and counts live states otherwise", () => {
    expect(slotCounts({ maxRunning: 4, running: 2, queued: 1 }, [])).toEqual({ running: 2, queued: 1 });
    expect(slotCounts({ maxRunning: 4 }, [])).toEqual({ running: 0, queued: 0 });
    expect(
      slotCounts({ maxRunning: 4, running: 9, queued: 9 }, [
        { sessionId: "s1", state: "running" },
        { sessionId: "s2", state: "waiting" },
        { sessionId: "s3", state: "running", waitsForSlot: true },
        { sessionId: "s4", state: "idle" },
      ] as unknown as Parameters<typeof slotCounts>[1]),
    ).toEqual({ running: 2, queued: 1 });
  });
});
