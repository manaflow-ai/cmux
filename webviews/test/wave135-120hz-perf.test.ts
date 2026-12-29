import { describe, expect, test } from "bun:test";
import {
  DEFAULT_KEY_STYLE_SETTINGS,
  configureKeyStyle,
  createListKeys,
  keyStyleSnapshot,
  readKeyStyleSettings,
  strokeMatches,
  subscribeKeyStyle,
} from "../src/ui/keyStyle";
import { clippedBottomOf, coverClip } from "../src/agent-session/acpmux/conversation/turnFold";
import { SlackAwakeController, parseSlackAwake, spentToday } from "../src/pages/settings/slackAwake";
import { HomeSheets } from "../src/pages/home-channels/sheets";
import { ChiefViewsStore } from "../src/pages/chief-views/store";

describe("Wave 135 120Hz perf optimizations", () => {
  test("keyStyle handles multi-key sequences, Digit code matching, and COW subscriber notifications", () => {
    expect(readKeyStyleSettings(null)).toBe(DEFAULT_KEY_STYLE_SETTINGS);
    expect(readKeyStyleSettings({ "app.keyStyle": "standard", "app.shortcutLayout": "followLayout" })).toBe(
      DEFAULT_KEY_STYLE_SETTINGS,
    );
    expect(strokeMatches("followLayout", "1", { code: "Digit1", key: "&", mods: [] })).toBe(true);
    expect(strokeMatches("followLayout", "[", { code: "BracketLeft", key: "ü", mods: [] })).toBe(true);

    const vimKeys = createListKeys("vim", "followLayout");
    expect(vimKeys.feed({ code: "KeyJ", key: "j", mods: [] }, false)).toBe("list.next");
    expect(vimKeys.feed({ code: "KeyJ", key: "j", mods: [] }, true)).toBe("pass");
    expect(vimKeys.feed({ code: "KeyG", key: "g", mods: [] }, false)).toBe("pending");
    expect(vimKeys.feed({ code: "KeyG", key: "g", mods: [] }, false)).toBe("list.first");
    vimKeys.reset();

    const calls: string[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = subscribeKeyStyle(() => {
      calls.push("A");
      unsubB?.();
    });
    unsubB = subscribeKeyStyle(() => {
      calls.push("B");
    });
    try {
      configureKeyStyle({ "app.keyStyle": "vim", "app.shortcutLayout": "qwertyPositions" });
      expect(calls).toEqual(["A"]);
      expect(keyStyleSnapshot()).toEqual({ keyStyle: "vim", shortcutLayout: "qwertyPositions" });
      // No-op repeat triggers no listener
      configureKeyStyle({ "app.keyStyle": "vim", "app.shortcutLayout": "qwertyPositions" });
      expect(calls).toEqual(["A"]);
    } finally {
      unsubA();
      unsubB?.();
      configureKeyStyle(DEFAULT_KEY_STYLE_SETTINGS);
    }
  });

  test("turnFold clippedBottomOf parses inset bottom without map allocations and coverClip computes overlap", () => {
    const el = { style: { clipPath: "inset(-4096px -4096px 14px -4096px)" } } as unknown as HTMLElement;
    expect(clippedBottomOf(el)).toBe(14);
    const none = { style: { clipPath: "" } } as unknown as HTMLElement;
    expect(clippedBottomOf(none)).toBe(0);

    const clip = coverClip(
      { from: 100, to: 100, height: 60, padTop: 4, padBottom: 4 },
      [{ from: 140, to: 110, height: 40, padTop: 4, padBottom: 4 }],
      0,
    );
    expect(clip).toBeDefined();
    expect(clip?.[0]?.clipPath).toContain("inset(");
  });

  test("slackAwake parseSlackAwake, spentToday, and SlackAwakeController COW listeners work cleanly", async () => {
    const parsed = parseSlackAwake({
      allowance_seconds: 3600,
      default_seconds: 3600,
      max_seconds: 28800,
      days: 7,
      senders: [
        { slack_team: "T1", slack_user: "U1", sender_is_owner: false, day: "2026-12-29", seconds: 900, turns: 2 },
        { slack_team: "T1", slack_user: "U1", sender_is_owner: false, day: "2026-12-29", seconds: 900, turns: 3 },
        { slack_team: "T1", slack_user: "U2", sender_is_owner: true, day: "2026-12-29", seconds: 300, turns: 1 },
      ],
      names: { U1: "Alice", U2: "Owner" },
    });
    expect(parsed).not.toBeNull();
    expect(parseSlackAwake({ allowance_seconds: -1 })).toBeNull();
    expect(parseSlackAwake({ ...parsed, names: { U1: 123 } })).toBeNull();

    const rows = spentToday(parsed!, "2026-12-29", parsed!.names);
    expect(rows.length).toBe(2);
    expect(rows[0]).toEqual({ user: "U1", name: "Alice", owner: false, seconds: 1800, turns: 5, used: 0.5 });
    expect(rows[1]?.used).toBeNull();

    const controller = new SlackAwakeController({
      call: async <R>() => parsed as unknown as R,
    });
    const calls: string[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = controller.subscribe(() => {
      calls.push("A");
      unsubB?.();
    });
    unsubB = controller.subscribe(() => {
      calls.push("B");
    });
    await controller.refresh();
    expect(calls).toEqual(["A"]);
    expect(controller.getSnapshot().phase).toBe("ready");
    unsubA();
    controller.dispose();
  });

  test("HomeSheets COW listeners handle mid-emit unsubscribe cleanly", () => {
    const sheets = new HomeSheets(null, null, { open: async () => {}, fail: () => {} });
    const calls: string[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = sheets.subscribe(() => {
      calls.push("A");
      unsubB?.();
    });
    unsubB = sheets.subscribe(() => {
      calls.push("B");
    });
    sheets.show({ kind: "newMessage" });
    expect(calls).toEqual(["A"]);
    expect(sheets.getSnapshot().route).toEqual({ kind: "newMessage" });
    unsubA();
  });

  test("ChiefViewsStore COW listeners and layout toggle/show preserve ordering without intermediate spread arrays", () => {
    const views = [
      { id: "agents", defaultOn: true },
      { id: "fleet", defaultOn: false },
      { id: "landing", defaultOn: true },
    ] as const;
    const store = new ChiefViewsStore(null, views, { persist: false });
    const calls: string[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = store.subscribe(() => {
      calls.push("A");
      unsubB?.();
    });
    unsubB = store.subscribe(() => {
      calls.push("B");
    });

    store.toggle("fleet");
    expect(calls).toEqual(["A"]);
    expect(store.getSnapshot().layout.enabled).toEqual(["agents", "fleet", "landing"]);

    store.show("fleet", "split");
    expect(store.getSnapshot().layout.side).toEqual({ id: "fleet", placement: "split" });

    store.toggle("agents");
    expect(store.getSnapshot().layout.enabled).toEqual(["fleet", "landing"]);
    expect(store.getSnapshot().layout.main).toBe("landing");
    unsubA();
  });
});
