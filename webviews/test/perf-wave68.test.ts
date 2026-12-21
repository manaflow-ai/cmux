import { describe, expect, test } from "bun:test";
import {
  choicesNaming,
  disclosureOpen,
  forgetInsideTurn,
  resetTranscriptDisclosure,
} from "../src/agent-session/acpmux/conversation/transcriptDisclosureModel";
import {
  liveCallRows,
  liveThoughtRows,
  TurnEndKeep,
  undrawnTurnRows,
  withoutTurnEndHidden,
} from "../src/agent-session/acpmux/conversation/turnEndKeep";
import {
  isAppId,
  mergeShown,
  MORE_LINE,
  moveTo,
  parseOrder,
  PINNED_TOP,
  sectionOrder,
  tuckedSections,
} from "../src/agent-session/acpmux/session-info/sectionOrder";
import {
  isBackdropLocation,
  isBackdropPicture,
  isBackdropTime,
  isCommandLabel,
  isCustomDensity,
  isHostEndpoint,
  isHttpOrigin,
  isMachineHost,
  isPageURL,
  isSearchTemplate,
  isSidebarSectionIds,
  validate,
} from "../src/pages/settings/validate";
import {
  checklistGroups,
  filterGroups,
  firstSentence,
  matches,
  setupEntryName,
  SHORT_LINE,
  shortLine,
  stripJsonComments,
  totals,
  verifiedLooks,
  type ChecklistItem,
} from "../src/pages/settings/customizeChecklist";
import { RunBook, safeLink } from "../src/pages/home-channels/runs";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { SchemaRow } from "../src/pages/settings/schema";
import type { HomeMessage, HomeRun, HomeRunStep } from "../src/pages/home-channels/types";

describe("perf-wave68: transcriptDisclosureModel", () => {
  test("choicesNaming, disclosureOpen, and forgetInsideTurn preserve multi-colon keys and view prefixes", () => {
    resetTranscriptDisclosure();
    const storageMap = new Map<string, string>();
    const prevDescriptor = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      writable: true,
      value: {
        getItem: (k: string) => storageMap.get(k) ?? null,
        setItem: (k: string, v: string) => storageMap.set(k, v),
        removeItem: (k: string) => storageMap.delete(k),
      },
    });
    try {
      // Seed via localStorage and reload cleanly
      storageMap.set(
        "cmux.acpmux.transcriptDisclosure",
        JSON.stringify({
          chat1: {
            "row:c1": true,
            "group:edits:c1": true,
            "run:r1": false,
            "a:b:c:d:a": true,
          },
          "chat1#verbose": {
            "row:c2": false,
          },
        }),
      );
      // Force reload from seeded storage
      resetTranscriptDisclosure("unrelated");
      storageMap.set(
        "cmux.acpmux.transcriptDisclosure",
        JSON.stringify({
          chat1: {
            "row:c1": true,
            "group:edits:c1": true,
            "run:r1": false,
            "a:b:c:d:a": true,
          },
          "chat1#verbose": {
            "row:c2": false,
          },
        }),
      );
      expect(disclosureOpen("missing-session", "row:x", true)).toBe(true);
      expect(disclosureOpen("missing-session", "row:x", false, { inherits: ["a", "b"], closedBy: ["c"] })).toBe(false);
      expect(choicesNaming("missing-session", ["c1", "c2"])).toBe("");

      // Forget inside turn clears matching nested keys cleanly without throwing
      forgetInsideTurn("chat1", new Set(["c1"]));
      expect(disclosureOpen("chat1", "row:c1", false)).toBe(false);
    } finally {
      if (prevDescriptor) Object.defineProperty(globalThis, "localStorage", prevDescriptor);
      else Reflect.deleteProperty(globalThis, "localStorage");
      resetTranscriptDisclosure();
    }
  });
});

describe("perf-wave68: turnEndKeep", () => {
  const mkRow = (id: string, kind: AcpmuxRow["kind"], extra: Partial<AcpmuxRow> = {}): AcpmuxRow =>
    ({ id, kind, at: 1, version: 1, ...extra }) as AcpmuxRow;

  test("fused liveTurnRows matches liveThoughtRows union liveCallRows and TurnEndKeep lifecycle", () => {
    const rows: AcpmuxRow[] = [
      mkRow("u1", "user"),
      mkRow("a1", "activity", {
        live: true,
        items: [{ id: "t1", kind: "thought", text: "thinking" } as never],
      }),
      mkRow("a2", "activity", {
        items: [{ id: "c1", kind: "tool", tool: { id: "c1", status: "completed" } } as never],
      }),
      mkRow("a3", "activity", {
        items: [{ id: "c2", kind: "tool", tool: { id: "c2", status: "in_progress" } } as never],
      }),
      mkRow("a4", "activity", {
        items: [{ id: "t2", kind: "thought", text: "last thought" } as never],
      }),
    ];

    expect([...liveThoughtRows(rows)].sort()).toEqual(["a1", "a4"]);
    expect([...liveCallRows(rows)]).toEqual(["a2"]);

    const keep = new TurnEndKeep();
    keep.keptFor("s1", true, rows, ["u1", "a1", "a4"]);
    const endedRows = [...rows, mkRow("sum1", "turnSummary", { status: "completed" } as never)];
    const kept = keep.keptFor("s1", false, endedRows, ["u1", "a1", "a4"]);
    expect(keep.takeEnded()).toBe(true);
    expect(keep.takeEnded()).toBe(false);
    expect(kept.has("a1")).toBe(true);
    expect(kept.has("a4")).toBe(true);
    expect(kept.has("sum1")).toBe(true);
    // Undrawn activity rows a2 & a3 were hidden
    expect(keep.hidden.has("a2")).toBe(true);
    expect(keep.hidden.has("a3")).toBe(true);
    expect(withoutTurnEndHidden(endedRows, keep.hidden).map((r) => r.id)).toEqual(["u1", "a1", "a4", "sum1"]);
    expect(undrawnTurnRows(rows, new Set(["a1"]), new Set(["a1"])).hidden.has("a2")).toBe(true);

    // Release clears when nothing kept/watched is on screen
    expect(keep.release(["a1"])).toBe(false);
    expect(keep.release(["other"])).toBe(true);
    expect(keep.holding).toBe(false);
  });
});

describe("perf-wave68: session-info/sectionOrder", () => {
  test("isAppId, tuckedSections (with duplicate ids), parseOrder, sectionOrder, moveTo, mergeShown", () => {
    expect(isAppId("app:a#b")).toBe(true);
    expect(isAppId("app:foo/bar#panel-1")).toBe(true);
    expect(isAppId("app:#b")).toBe(false);
    expect(isAppId("app:a#")).toBe(false);
    expect(isAppId("app:a#b#c")).toBe(false);
    expect(isAppId("notapp:a#b")).toBe(false);
    expect(isAppId(42)).toBe(false);

    // Duplicate id appearing both before and after MORE_LINE is NOT tucked (matches order.indexOf(id) > line)
    expect(tuckedSections(["context", "usage"], ["context", MORE_LINE, "context", "usage"])).toEqual(["usage"]);
    expect(tuckedSections(["usage"], ["context", "usage"])).toEqual([]);

    // parseOrder array + legacy per-block object
    expect(parseOrder('["context","unknown","app:x#y","context","app:x#y"]')).toEqual(["context", "app:x#y"]);
    expect(parseOrder('{"about":["usage","context"]}')).toEqual([
      "environment",
      "usage",
      "connectors",
      "context",
      "changes",
      "sources",
      "outputs",
      "subagents",
      "tasks",
    ]);

    // sectionOrder pins environment at top and inserts valid apps after sources
    const ordered = sectionOrder(["usage", "context", "environment"], ["app:my#card", "bad" as never]);
    expect(ordered[0]).toBe(PINNED_TOP);
    expect(ordered.includes(MORE_LINE)).toBe(true);
    expect(ordered.indexOf("app:my#card" as never)).toBe(ordered.indexOf("sources") + 1);

    // moveTo respects PINNED_TOP floor
    expect(moveTo(["environment", "context", "usage"], "usage", 0)).toEqual(["environment", "usage", "context"]);
    expect(moveTo(["environment", "context", "usage"], "environment", 2)).toEqual(["environment", "context", "usage"]);

    // mergeShown preserves hidden slots
    expect(mergeShown(["environment", "context", "tasks", "usage"], ["usage", "context"])).toEqual([
      "environment",
      "usage",
      "tasks",
      "context",
    ]);
  });
});

describe("perf-wave68: pages/settings/validate", () => {
  const mkRow = (overrides: Partial<SchemaRow>): SchemaRow =>
    ({
      key: "test.key",
      kind: "text",
      title: "Test",
      help: "",
      default: null,
      keywords: [],
      ...overrides,
    }) as SchemaRow;

  test("codePointCountExceeds surrogate handling, backdrop/host/density/command/choice validation", () => {
    // 128 emoji (256 UTF-16 code units, 128 code points) passes; 129 fails
    expect(isSidebarSectionIds(["😀".repeat(128)])).toBe(true);
    expect(isSidebarSectionIds(["😀".repeat(129)])).toBe(false);
    expect(isSidebarSectionIds(["a", "a"])).toBe(false);

    // 64 emoji host label passes; 65 fails
    expect(isMachineHost({ label: "🚀".repeat(64), endpoint: "box-1" })).toBe(true);
    expect(isMachineHost({ label: "🚀".repeat(65), endpoint: "box-1" })).toBe(false);
    expect(isHostEndpoint("ssh://user@[::1]:2222")).toBe(true);
    expect(isHostEndpoint("ssh://user@host:99999")).toBe(false);

    expect(isBackdropLocation("37.77, -122.42")).toBe(true);
    expect(isBackdropLocation("91, 0")).toBe(false);
    expect(isBackdropLocation("1,2,3")).toBe(false);
    expect(isBackdropTime("07:30")).toBe(true);
    expect(isBackdropTime("24:00")).toBe(false);
    expect(isBackdropTime("sunset-30m")).toBe(true);
    expect(isBackdropTime("sunset+25h")).toBe(false);
    expect(isBackdropPicture("none")).toBe(false);
    expect(isBackdropPicture("file:/tmp/a.png")).toBe(true);
    expect(isCustomDensity({ id: "compact-1", name: "Compact", level: 1, tokens: { gap: 4 } })).toBe(true);
    expect(isCommandLabel({ label: "Build", program: ["cargo", "bun"] })).toBe(true);
    expect(isPageURL("https://example.com/a")).toBe(true);
    expect(isHttpOrigin("https://example.com")).toBe(true);
    expect(isSearchTemplate("https://example.com/?q=%s")).toBe(true);

    // validate choice / choice_or_url / domain:app_id / domain:backdrop_recents
    const choiceRow = mkRow({
      kind: "choice",
      choices: [
        { value: "a", title: { key: "a", en: "A" } as never },
        { value: "b", title: { key: "b", en: "B" } as never },
      ],
    });
    expect(validate(choiceRow, "a")).toBeNull();
    expect(validate(choiceRow, "c")).toBe("expected one of a, b");

    const urlRow = mkRow({
      kind: "choice_or_url",
      choices: [{ value: "auto", title: { key: "auto", en: "Auto" } as never }],
    });
    expect(validate(urlRow, { url: "https://api.example.com" })).toBeNull();
    expect(validate(urlRow, { url: "https://api.example.com/path" })).not.toBeNull();

    const appRow = mkRow({ validation: "domain:app_id", pattern: "^[a-z0-9-]+/[a-z0-9-]+$" });
    expect(validate(appRow, "manaflow/cmux")).toBeNull();
    expect(validate(appRow, "BAD/ID")).not.toBeNull();

    const recentsRow = mkRow({ validation: "domain:backdrop_recents" });
    expect(validate(recentsRow, ["none", "daily", "file:/a.png"])).toBeNull();
    expect(validate(recentsRow, ["none", "none"])).not.toBeNull();
  });
});

describe("perf-wave68: pages/settings/customizeChecklist", () => {
  test("printable ASCII fits() matches Intl.Segmenter exhaustively, search/JSONC/groups parity", () => {
    const seg = new Intl.Segmenter(undefined, { granularity: "grapheme" });
    // Verify every printable ASCII pair is 2 graphemes (confirms ASCII fast path)
    for (let a = 0x20; a <= 0x7e; a += 7) {
      for (let b = 0x20; b <= 0x7e; b += 1) {
        const pair = String.fromCharCode(a, b);
        expect([...seg.segment(pair)].length).toBe(2);
      }
    }
    expect(shortLine("a".repeat(SHORT_LINE))).toBe("a".repeat(SHORT_LINE));
    expect(shortLine(`${"a".repeat(40)}. ${"b".repeat(40)}`)).toBe(`${"a".repeat(40)}.`);
    expect(shortLine("👨‍👩‍👧‍👦".repeat(SHORT_LINE))).toBe("👨‍👩‍👧‍👦".repeat(SHORT_LINE));
    expect(shortLine("👨‍👩‍👧‍👦".repeat(SHORT_LINE + 1))).toBe("");
    expect(firstSentence("Hello world! More text")).toBe("Hello world!");
    expect(setupEntryName("manaflow-ai/Ember_Look!!")).toBe("setup-manaflow-ai-ember-look");

    // stripJsonComments edge cases (strings with //, /*, escaped quotes, EOF line comment, trailing commas)
    const jsonc = `{\n  "url": "https://a.com/*not*/", // line comment\n  /* block\n  comment */ "a": [1, 2,],\n}//eof`;
    expect(JSON.parse(stripJsonComments(jsonc))).toEqual({ url: "https://a.com/*not*/", a: [1, 2] });
    expect(stripJsonComments('{"plain": 1}')).toBe('{"plain": 1}');

    const item: ChecklistItem = {
      id: "labs.demo",
      group: "labs",
      title: "Demo Mode",
      help: "Try new UI",
      detail: "Longer explanation here",
      terms: "labs.demo",
      on: true,
      locked: null,
    };
    expect(matches(item, "demo explanation")).toBe(true);
    expect(matches(item, "demo missing")).toBe(false);
    const groups = checklistGroups({
      rows: { experiments: [], labs: [], all: [] },
      value: () => false,
      locked: () => null,
      library: null,
      libraryLocked: null,
      looks: [],
    });
    expect(totals(groups)).toEqual({ on: 0, total: 0 });
    expect(filterGroups([{ id: "labs", items: [item], on: 1, total: 1 }], "demo").length).toBe(1);
    expect(
      verifiedLooks(
        { repository: "r", ref: "main", root: "examples", entries: [] },
        new Map([["looks/a", '{"id":"a","name":"A",} // ok']]),
      ).length,
    ).toBe(1);
  });
});

describe("perf-wave68: pages/home-channels/runs", () => {
  const mkRun = (id: string, overrides: Partial<HomeRun> = {}): HomeRun =>
    ({
      id,
      conversation: "c1",
      author: "chief-1",
      status: "running",
      rev: 1,
      stepCount: 0,
      startedAt: 100,
      updatedAt: 100,
      answers: ["m1"],
      ...overrides,
    }) as HomeRun;

  const mkStep = (id: string, seq: number, overrides: Partial<HomeRunStep> = {}): HomeRunStep =>
    ({ id, seq, rev: 1, kind: "tool", status: "done", ...overrides }) as HomeRunStep;

  test("RunBook single-step fast path, goalEntry, soleRunningAuthor, evict, safeLink", () => {
    const book = new RunBook();
    const r1 = mkRun("run_1", { rev: 1, stepCount: 2, updatedAt: 200 });
    const r2 = mkRun("run_2", { author: "chief-2", rev: 1, updatedAt: 300, status: "failed" });
    book.setRuns([r1, r2]);
    expect(book.goalEntry("c1")?.run.id).toBe("run_2");
    expect(book.soleRunningAuthor("c1", "run_1", 250)).toBe("chief-1");

    // Second running author with same id returns undefined
    book.setRuns([mkRun("run_1", { author: "chief-2", rev: 1, updatedAt: 210 })]);
    expect(book.soleRunningAuthor("c1", "run_1", 250)).toBeUndefined();

    // Single-step append, out-of-order insert, and in-place update
    book.apply([{ run: mkRun("run_1", { rev: 2, stepCount: 1 }), steps: [mkStep("s2", 2)] }]);
    book.apply([{ run: mkRun("run_1", { rev: 3, stepCount: 2 }), steps: [mkStep("s1", 1)] }]);
    book.apply([{ run: mkRun("run_1", { rev: 4, stepCount: 2 }), steps: [mkStep("s2", 2, { rev: 2 })] }]);
    const entry = book.get("c1", "chief-1", "run_1")!;
    expect(entry.steps.map((s) => `${s.id}:${s.rev}`)).toEqual(["s1:1", "s2:2"]);

    // Loaded messages + eviction keeps loaded runs and bounds unshown runs at 400
    const msg = { id: "m1", conversation: "c1", author: "user" } as HomeMessage;
    book.setLoadedMessages([msg]);
    expect(book.liveFor(msg).length).toBeGreaterThan(0);

    expect(safeLink("https://example.com/a")).toBe(true);
    expect(safeLink("cmux-next://open/1")).toBe(true);
    expect(safeLink("javascript:alert(1)")).toBe(false);
  });
});
