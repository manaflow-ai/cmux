import { afterEach, describe, expect, test } from "bun:test";
import {
  dissipateUnread,
  hideUnreadBanner,
  markUnreadRead,
  noteUnreadCount,
  noteUnreadMounted,
  noteUnreadNews,
  noteUnreadSide,
  readUnread,
  resetUnreadForTest,
  sinceDone,
  subscribeUnread,
} from "../src/agent-session/acpmux/conversation/unreadState";
import {
  dictationSourceName,
  handoffFailure,
  refreshDictationApps,
  setDictationApps,
  type InstalledDictationApp,
} from "../src/agent-session/acpmux/dictationSources";
import {
  dockSections,
  morphFace,
  notePaneOpened,
  openTools,
  readTopRightLayout,
  recentPanes,
  resetRecentPanes,
  subscribeRecentPanes,
} from "../src/agent-session/acpmux/header/topRightLayout";
import type { HeaderQuickTool } from "../src/agent-session/acpmux/header/headerQuickTools";
import { inlineChatFloor, resetSummaryCards } from "../src/agent-session/acpmux/summary/cardState";
import {
  applyUndo,
  cancelUndo,
  checkUndo,
  resetUndoStoreForTest,
  setUndoCall,
  undoStoreStats,
} from "../src/agent-session/acpmux/turnChanges/undoStore";
import type { EditedFile } from "../src/agent-session/acpmux/turnChanges/model";
import { ChatWidgetMount } from "../src/apps/scene/chatWidgetClient";
import {
  CommunityStore,
  communityDetail,
  communityRow,
  elsewhereRow,
  parseCommunityRoute,
} from "../src/pages/apps/community";
import { AppsOps } from "../src/pages/apps/types";
import type { PageClient } from "../src/pages/shared/pageClient";

async function flushMicrotasks(turns = 8): Promise<void> {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

afterEach(() => {
  resetUnreadForTest();
  resetRecentPanes();
  resetUndoStoreForTest();
  resetSummaryCards();
  setDictationApps([]);
});

describe("Wave 119 120Hz perf regressions", () => {
  test("unreadState short-circuits repeated no-op writes without reallocating or notifying", () => {
    let notifications = 0;
    const stop = subscribeUnread(() => {
      notifications += 1;
    });
    try {
      noteUnreadMounted("m1");
      expect(notifications).toBe(1);
      const firstView = readUnread();

      // Re-mounting same mark is a no-op
      noteUnreadMounted("m1");
      expect(notifications).toBe(1);
      expect(readUnread()).toBe(firstView);

      noteUnreadSide("m1", "above");
      expect(notifications).toBe(2);
      const afterSide = readUnread();

      // Identical observer side update preserves snapshot identity and skips notify
      noteUnreadSide("m1", "above");
      expect(notifications).toBe(2);
      expect(readUnread()).toBe(afterSide);

      noteUnreadNews("m1", true);
      expect(notifications).toBe(3);
      const afterNews = readUnread();
      noteUnreadNews("m1", true);
      expect(notifications).toBe(3);
      expect(readUnread()).toBe(afterNews);

      noteUnreadCount("m1", 5);
      expect(notifications).toBe(4);
      const afterCount = readUnread();
      noteUnreadCount("m1", 5);
      expect(notifications).toBe(4);
      expect(readUnread()).toBe(afterCount);

      // Brand-new mark must still publish even if values match defaults
      hideUnreadBanner("m2");
      expect(notifications).toBe(5);
      expect(readUnread()?.mark).toBe("m2");
      expect(readUnread()?.hidden).toBe(true);
      const hiddenM2 = readUnread();
      hideUnreadBanner("m2");
      expect(notifications).toBe(5);
      expect(readUnread()).toBe(hiddenM2);

      sinceDone("m2", false);
      expect(notifications).toBe(6);
      const doneM2 = readUnread();
      sinceDone("m2", false);
      expect(notifications).toBe(6);
      expect(readUnread()).toBe(doneM2);

      dissipateUnread("m2");
      expect(notifications).toBe(7);
      const dissipatedM2 = readUnread();
      dissipateUnread("m2");
      expect(notifications).toBe(7);
      expect(readUnread()).toBe(dissipatedM2);

      markUnreadRead("m2");
      expect(notifications).toBe(7); // already seen + read + hidden
    } finally {
      stop();
    }
  });

  test("topRightLayout direct layout validation, COW listener snapshot, and small-order ranking", () => {
    expect(readTopRightLayout("row")).toBe("row");
    expect(readTopRightLayout("morph")).toBe("morph");
    expect(readTopRightLayout("tabStrip")).toBe("tabStrip");
    expect(readTopRightLayout("dock")).toBe("dock");
    expect(readTopRightLayout("unknown")).toBeUndefined();
    expect(readTopRightLayout(null)).toBeUndefined();

    const calls: string[] = [];
    let unsub2: (() => void) | undefined;
    const unsub1 = subscribeRecentPanes(() => {
      calls.push("a");
      unsub2?.();
    });
    unsub2 = subscribeRecentPanes(() => {
      calls.push("b");
    });
    try {
      notePaneOpened("browser");
      expect(recentPanes()).toEqual(["browser"]);
      // Snapshot captured before unsubscribe: both notified during this dispatch
      expect(calls).toEqual(["a", "b"]);
      notePaneOpened("browser"); // already front -> no-op
      expect(calls).toEqual(["a", "b"]);
      notePaneOpened("changes");
      expect(recentPanes()).toEqual(["changes", "browser"]);
      expect(calls).toEqual(["a", "b", "a"]);
    } finally {
      unsub1();
      unsub2();
    }

    const mkTool = (id: HeaderQuickTool["id"], pressed: boolean): HeaderQuickTool => ({
      id,
      label: id,
      icon: "terminal" as HeaderQuickTool["icon"],
      pressed,
      run: () => {},
    });
    const tools = [mkTool("terminal", true), mkTool("browser", true), mkTool("changes", false)];
    expect(openTools(tools, ["browser", "terminal"]).map((t) => t.id)).toEqual(["browser", "terminal"]);
    expect(morphFace(tools, ["browser", "terminal"])?.id).toBe("browser");
    expect(openTools(tools, []).map((t) => t.id)).toEqual(["terminal", "browser"]);
    const sections = dockSections(tools, ["changes", "browser"]);
    expect(sections.open.map((t) => t.id)).toEqual(["browser", "terminal"]);
    expect(sections.recent.map((t) => t.id)).toEqual(["changes"]);
    expect(sections.more).toEqual([]);
  });

  test("undoStore filters revertable files without closures and clears on cancel", async () => {
    const calls: Array<{ apply: boolean; paths: string[] }> = [];
    setUndoCall(async (files, apply) => {
      calls.push({ apply, paths: files.map((f) => f.path) });
      if (!apply) {
        return {
          files: [
            { path: "a.ts", status: "wouldRevert" },
            { path: "b.ts", status: "changed" },
            { path: "c.ts", status: "wouldTrash" },
          ],
        };
      }
      return {
        files: [
          { path: "a.ts", status: "reverted" },
          { path: "c.ts", status: "trashed" },
        ],
      };
    });

    const edited: EditedFile[] = [
      { path: "a.ts", added: 1, removed: 0, undo: { kind: "revert", before: "old", after: "new" } },
      { path: "b.ts", added: 1, removed: 0, undo: { kind: "revert", before: "old", after: "new" } },
      { path: "c.ts", added: 2, removed: 0, undo: { kind: "trash", after: "new" } },
    ];
    await checkUndo("row-1", edited);
    expect(undoStoreStats().entries).toBe(1);
    await applyUndo("row-1", edited);
    expect(calls).toEqual([
      { apply: false, paths: ["a.ts", "b.ts", "c.ts"] },
      { apply: true, paths: ["a.ts", "c.ts"] },
    ]);
    cancelUndo("row-1");
    expect(undoStoreStats().entries).toBe(0);
  });

  test("dictationSources rejects Object.prototype keys via Object.hasOwn and parses valid apps", async () => {
    const hadWindow = "window" in globalThis;
    const prevWindow = (globalThis as { window?: unknown }).window;
    const prevActions = (prevWindow as { cmuxAcpmuxActions?: Record<string, unknown> } | undefined)?.cmuxAcpmuxActions;
    const targetWin = (prevWindow ?? {}) as { cmuxAcpmuxActions?: Record<string, (params: unknown) => unknown> };
    if (!hadWindow) (globalThis as { window?: unknown }).window = targetWin;
    targetWin.cmuxAcpmuxActions = {
      ...prevActions,
      "dictation.sources": () => ({
        sources: [
          { id: "toString", bundleId: "bad" },
          { id: "constructor", bundleId: "bad" },
          { id: "claude", bundleId: "com.anthropic.claudefordesktop" },
          { id: "wisprFlow", bundleId: 123 },
          { id: "chatgpt", bundleId: "com.openai.chat" },
        ],
      }),
    };
    try {
      refreshDictationApps();
      await flushMicrotasks();
      const t = (key: string, params?: Record<string, string | number>) => (params ? `${key}:${params.name}` : key);
      expect(dictationSourceName("cmux", t as never)).toBe("cmux");
      expect(dictationSourceName("claude", t as never)).toBe("Claude");
      expect(handoffFailure("dictation.app_not_installed", "claude", t as never)).toBe(
        "dictation.handoff.notInstalled:Claude",
      );
      const apps: InstalledDictationApp[] = [{ id: "claude", bundleId: "com.anthropic.claudefordesktop" }];
      setDictationApps(apps);
    } finally {
      if (!hadWindow) delete (globalThis as { window?: unknown }).window;
      else targetWin.cmuxAcpmuxActions = prevActions as Record<string, (params: unknown) => unknown> | undefined;
    }
  });

  test("ChatWidgetMount COW listeners notify safely on mount and stop", async () => {
    const calls: string[] = [];
    const fakeClient = {
      call: async (op: string) => {
        if (op === "cmux.apps.panels.route") {
          return {
            widget: {
              app: "ext.demo",
              interface: "widget",
              title: "Demo",
              context: { ok: true },
            },
          };
        }
        if (op === "cmux.apps.panels.mount") {
          return { mount_id: "m-1", asset_base: "https://assets.example/" };
        }
        return {};
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;

    const mount = new ChatWidgetMount(fakeClient, { key: "k1", app: "ext.demo" });
    const stop1 = mount.subscribe(() => calls.push("l1"));
    const stop2 = mount.subscribe(() => calls.push("l2"));
    try {
      mount.start();
      await flushMicrotasks(12);
      expect(mount.getSnapshot()?.panel.title).toBe("Demo");
      expect(calls).toEqual(["l1", "l2"]);
      mount.stop();
      expect(mount.getSnapshot()).toBeUndefined();
      expect(calls).toEqual(["l1", "l2", "l1", "l2"]);
    } finally {
      stop1();
      stop2();
    }
  });

  test("community parseCommunityRoute, row/detail parsing, and CommunityStore reload/install", async () => {
    expect(parseCommunityRoute("")).toEqual({ active: false, ref: undefined });
    expect(parseCommunityRoute("#community")).toEqual({ active: true, ref: undefined });
    expect(parseCommunityRoute("#/community")).toEqual({ active: true, ref: undefined });
    expect(parseCommunityRoute("#///community/sub?ref=gh/a/b")).toEqual({ active: true, ref: "gh/a/b" });
    expect(parseCommunityRoute("#/community?ref=gh/a/b?ignored")).toEqual({ active: true, ref: "gh/a/b" });
    expect(parseCommunityRoute("#/community?ref=")).toEqual({ active: true, ref: undefined });
    expect(parseCommunityRoute("##community")).toEqual({ active: false, ref: undefined });
    expect(parseCommunityRoute("#/other?ref=gh/a/b")).toEqual({ active: false, ref: undefined });

    const rawRow = {
      source: "community",
      ref: "github.com/cmux/ext",
      name: "Ext",
      kind: "snippet",
      install_app: "github.com/cmux/ext@abc",
      commit: "abc",
      categories: ["tools", 42, "ai"],
      downloads: 12.9,
      stars: -1,
    };
    const row = communityRow(rawRow);
    expect(row?.categories).toEqual(["tools", "ai"]);
    expect(row?.downloads).toBe(12);
    expect(row?.stars).toBe(0);

    const detail = communityDetail({
      ...rawRow,
      readme: "# Hello",
      screenshots: ["a.png", "", 7, "b.png"],
      versions: [
        { version: "1.0.0", tag: "v1", commit: "abc" },
        { version: "", tag: "v0", commit: "bad" },
      ],
    });
    expect(detail?.screenshots).toEqual(["a.png", "b.png"]);
    expect(detail?.versions).toEqual([{ version: "1.0.0", tag: "v1", commit: "abc", date: undefined }]);

    expect(
      elsewhereRow({
        action: "install_on_this_mac",
        ref: "github.com/cmux/ext",
        install_app: "github.com/cmux/ext@abc",
        commit: "abc",
      })?.kind,
    ).toBe("extension");

    const installedApps: string[] = [];
    const fakeClient: Pick<PageClient, "call" | "subscribe"> = {
      call: async <T>(op: string): Promise<T> => {
        if (op === AppsOps.catalogList) {
          return {
            source: "community",
            listings: [rawRow],
            on_other_devices: [
              {
                action: "install_on_this_mac",
                ref: "github.com/cmux/other",
                install_app: "github.com/cmux/other@def",
                commit: "def",
              },
              { action: "ignored" },
            ],
          } as T;
        }
        return {} as T;
      },
      subscribe: async () => () => {},
    };

    const store = new CommunityStore(
      fakeClient,
      async (app) => {
        installedApps.push(app);
      },
      "#/community",
    );
    let snaps = 0;
    const stop = store.subscribe(() => {
      snaps += 1;
    });
    try {
      await flushMicrotasks(12);
      const snap = store.getSnapshot();
      expect(snap.status).toBe("ready");
      expect(snap.rows.length).toBe(1);
      expect(snap.elsewhere.length).toBe(1);
      expect(snap.kinds).toEqual(["extension", "setup", "snippet"]);
      expect(snaps).toBeGreaterThan(0);

      await store.install("github.com/cmux/ext@abc");
      expect(installedApps).toEqual(["github.com/cmux/ext@abc"]);
      expect(store.getSnapshot().installing).toEqual([]);
    } finally {
      stop();
    }
  });

  test("summary cardState inlineChatFloor sanity check", () => {
    expect(inlineChatFloor({ min: 600, max: 760 }, 1)).toBeGreaterThanOrEqual(660);
    expect(inlineChatFloor({ min: 600, max: Number.POSITIVE_INFINITY }, 1)).toBe(660);
  });
});
