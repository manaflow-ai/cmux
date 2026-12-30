import { describe, expect, test } from "bun:test";
import {
  carriedEffortForModel,
  modelFamily,
  nearestLevel,
  reasoningChoices,
  sessionDroppedModel,
  shortModelName,
  unrestricted,
} from "../src/agent-session/acpmux/composerPickerModel";
import { quickChatName } from "../src/agent-session/acpmux/pane/quickHost";
import { LaunchSettle } from "../src/agent-session/acpmux/launchSettle";
import { focusedArea } from "../src/agent-session/acpmux/composerFocus";
import { handBackQuotes, restoreComposerPrompts } from "../src/agent-session/acpmux/composerRestore";
import { bookmarksHeard, setBookmarkTransport } from "../src/agent-session/acpmux/threadMinimap/bookmarks";
import { rankPalette } from "../src/pages/home-channels/paletteRank";
import { dedupeGitHubConnections } from "../src/pages/settings/components/githubIdentities";
import { SlackAwakeController, spentToday } from "../src/pages/settings/slackAwake";
import { heldThreads, searchThreads, surgeOfEvent } from "../src/agent-session/acpmux/conversation/surgeHold";
import { bottomStackBox, elementBox } from "../src/agent-session/acpmux/toastAvoidance";
import { JSDOM } from "jsdom";

describe("Wave 7B runtime hot-path optimizations", () => {
  test("composerPickerModel O(1) rung lookup, firstWord, reasoningChoices, and sessionDroppedModel", () => {
    expect(unrestricted("bypass-permissions")).toBe(true);
    expect(unrestricted("plan")).toBe(false);
    expect(shortModelName("Claude Opus 5.5", undefined, "Claude Code")).toBe("Opus 5.5");
    expect(shortModelName("Gemini 4 Neon", undefined, "Gemini CLI")).toBeUndefined();
    expect(modelFamily("Opus 5.5")).toBe("Opus");
    expect(modelFamily("Opus")).toBeUndefined();

    const choices = reasoningChoices(
      [{ value: "default" }, { value: "ultracode" }, { value: "low" }, { value: "medium" }, { value: "high" }],
      { efforts: ["low", "high"], defaultEffort: "high" },
      (k) => k,
    );
    expect(choices.map((c) => [c.id, c.recommended ?? false])).toEqual([
      ["low", false],
      ["high", true],
    ]);
    expect(nearestLevel("medium", choices)).toBe("high");
    expect(nearestLevel("ultracode", choices)).toBe("high");
    expect(carriedEffortForModel("minimal", { efforts: ["low", "high"], defaultEffort: "high" })).toBe("low");
    expect(
      sessionDroppedModel("gemini-4", [{ id: "model", currentValue: "gemini-3", options: [{ value: "gemini-3" }] }]),
    ).toBe(true);
    expect(
      sessionDroppedModel("gemini-3", [{ id: "model", currentValue: "gemini-3", options: [{ value: "gemini-3" }] }]),
    ).toBe(false);
  });

  test("quickChatName zero-alloc code-point slicing preserves surrogate pairs", () => {
    expect(quickChatName("\n\n  short prompt  \nsecond")).toBe("short prompt");
    const emojiLine = "😀".repeat(85);
    const trimmed = quickChatName(emojiLine)!;
    expect(Array.from(trimmed).length).toBe(80);
    expect(trimmed.length).toBe(160);
  });

  test("LaunchSettle reuses previous map, parses elementOf without split, and deduplicates same-frame shifts", () => {
    const settle = new LaunchSettle(1000);
    const f1 = new Map([["transcript-row:r1", { x: 0, y: 10, w: 100, h: 20 }]]);
    const f2 = new Map([["transcript-row:r1", { x: 0, y: 35, w: 100, h: 20 }]]);
    settle.frame(1010, f1);
    settle.frame(1030, f2);
    settle.shift(1035, "composer:box", 40);
    const report = settle.report();
    expect(report.element).toBe("composer");
    expect(report.maxMovePx).toBe(40);
    expect(report.shifts).toBe(1);
  });

  test("focusedArea extracts first class token without split array", () => {
    const dom = new JSDOM(
      '<!doctype html><html><body><button id="go" class="btn primary active">Go</button></body></html>',
    );
    try {
      const btn = dom.window.document.getElementById("go");
      expect(focusedArea(btn)).toBe("button#go.btn");
    } finally {
      dom.window.close();
    }
  });

  test("composerRestore handBackQuotes and restoreComposerPrompts avoid spread regressions", () => {
    const heldQuotes: { current: string[] | undefined } = { current: ["later"] };
    handBackQuotes({ current: null }, heldQuotes, ["first", "second"]);
    expect(heldQuotes.current).toEqual(["first", "second", "later"]);

    const restored: string[] = [];
    const heldBack: { current: { text: string; attachments: [] }[] | undefined } = { current: undefined };
    restoreComposerPrompts(
      {
        current: {
          restore: (text) => restored.push(text),
        },
      },
      heldBack,
      [
        { text: "one", attachments: [] },
        { text: "two", attachments: [] },
      ],
    );
    expect(restored).toEqual(["one\n\ntwo"]);
  });

  test("bookmarks settle reuses empty set and handles heard updates", () => {
    setBookmarkTransport(undefined);
    bookmarksHeard("sess-empty", []);
    bookmarksHeard("sess-nonempty", [4, 8]);
    setBookmarkTransport(undefined);
  });

  test("rankPalette single-batch fast path avoids Promise.all wrapper overhead", async () => {
    let calls = 0;
    const reply = await rankPalette({ entries: [{ title: "Alpha", sectionIndex: 0 }], query: "al" }, async (batch) => {
      calls += 1;
      expect(batch.entries.length).toBe(1);
      return { sections: [{ sectionIndex: 0, rows: [{ index: 0, score: 10, highlights: [0, 1] }] }] };
    });
    expect(calls).toBe(1);
    expect(reply.sections[0]!.rows[0]!.score).toBe(10);
  });

  test("dedupeGitHubConnections fast-paths <=1 and collapses duplicate permission rows", () => {
    expect(dedupeGitHubConnections([])).toEqual([]);
    const a = {
      id: "1",
      account: "Acme",
      status: "active",
      permissions: ["read"],
      canReconfigure: true,
      canDisconnect: true,
    } as never;
    const b = {
      id: "2",
      account: "acme",
      status: "active",
      permissions: ["read"],
      canReconfigure: true,
      canDisconnect: true,
    } as never;
    expect(dedupeGitHubConnections([a])).toEqual([a]);
    const collapsed = dedupeGitHubConnections([a, b]);
    expect(collapsed.length).toBe(1);
    expect(collapsed[0]!.id).toBe("2");
  });

  test("slackAwake spentToday fast-paths empty/single and SlackAwakeController notifies multi-listeners", async () => {
    expect(
      spentToday(
        { allowance_seconds: 3600, default_seconds: 3600, max_seconds: 7200, days: 1, senders: [] },
        "2026-12-30",
      ),
    ).toEqual([]);
    const single = spentToday(
      {
        allowance_seconds: 3600,
        default_seconds: 3600,
        max_seconds: 7200,
        days: 1,
        senders: [
          { slack_team: "T1", slack_user: "U1", sender_is_owner: false, day: "2026-12-30", seconds: 600, turns: 2 },
        ],
      },
      "2026-12-30",
      { U1: "Alice" },
    );
    expect(single.length).toBe(1);
    expect(single[0]!.name).toBe("Alice");

    const ctrl = new SlackAwakeController({
      call: (async () => ({
        allowance_seconds: 3600,
        default_seconds: 3600,
        max_seconds: 7200,
        days: 1,
        senders: [],
      })) as never,
    });
    let a = 0;
    let b = 0;
    const ua = ctrl.subscribe(() => {
      a += 1;
      ub();
    });
    const ub = ctrl.subscribe(() => {
      b += 1;
    });
    await ctrl.refresh();
    expect(a).toBe(1);
    expect(b).toBe(0);
    ua();
    ctrl.dispose();
  });

  test("surgeHold single-word searchThreads, single-thread heldThreads, and null msg fast path", () => {
    expect(surgeOfEvent("inbox", null, 1)).toBeUndefined();
    const list = heldThreads({
      threads: [
        { threadId: "t1", label: "Deploy review", from: ["bot"], count: 2, newestPreview: "Ready", newestAt: 10 },
      ],
    });
    expect(list.length).toBe(1);
    expect(searchThreads(list, "deploy").length).toBe(1);
    expect(searchThreads(list, "deploy ready").length).toBe(1);
    expect(searchThreads(list, "missing").length).toBe(0);
    expect(searchThreads(list, "").length).toBe(1);
  });

  test("toastAvoidance bottomStackBox and elementBox compute rounded bounds without per-child box allocs", () => {
    const dom = new JSDOM(
      '<!doctype html><html><body><div id="dock"><div id="c1"></div><div id="c2"></div></div></body></html>',
    );
    try {
      const dock = dom.window.document.getElementById("dock")!;
      const c1 = dom.window.document.getElementById("c1")!;
      const c2 = dom.window.document.getElementById("c2")!;
      c1.getBoundingClientRect = () =>
        ({ left: 10.2, top: 500.4, right: 200.6, bottom: 540.4, width: 190.4, height: 40 }) as DOMRect;
      c2.getBoundingClientRect = () =>
        ({ left: 5.4, top: 540.4, right: 250.2, bottom: 600.6, width: 244.8, height: 60.2 }) as DOMRect;
      expect(bottomStackBox(dock)).toEqual({ left: 5, top: 500, right: 250, bottom: 601 });
      expect(elementBox(c1)).toEqual({ left: 10, top: 500, right: 201, bottom: 540 });
    } finally {
      dom.window.close();
    }
  });
});
