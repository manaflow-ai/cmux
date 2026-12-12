import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { newTabScreenActions } from "../src/agent-session/acpmux/newtab/screenActions";

const ACPMUX = path.resolve(import.meta.dir, "../src/agent-session/acpmux");

describe("New Tab prompt submit transitions directly to chat without unloading/reloading", () => {
  test("screenActions.onAsk passes the sent prompt to leave() on both queued and non-queued starts so the premounted transcript never flashes EmptyState", async () => {
    const leftPayloads: Array<{ text: string; attachments: unknown[] } | undefined> = [];
    const calls: string[] = [];
    const actions = newTabScreenActions({
      callNative: async (method, params) => {
        calls.push(method);
        if (method === "chat.new") return "sess-1";
        if (method === "chat.send") {
          const accepted = params?.accepted as (() => void) | undefined;
          accepted?.();
        }
        return undefined;
      },
      cwd: "/Users/dev/Projects/cmux",
      chatCwd: "/Users/dev/Projects/cmux",
      leave: (sent) => {
        leftPayloads.push(sent);
      },
      selectSession: () => {},
      showAllChats: () => {},
      runShell: () => {},
    });

    await actions.onAsk("claude", "fix the bug", "/Users/dev/Projects/cmux", "claude-opus-4-6");
    expect(leftPayloads).toEqual([{ text: "fix the bug", attachments: [] }]);

    leftPayloads.length = 0;
    await actions.onAsk("claude", "no project prompt", undefined, "claude-opus-4-6", true);
    expect(leftPayloads).toEqual([{ text: "no project prompt", attachments: [] }]);
  });

  test("paneSnapshot flushes pendingSubmits only after window.cmuxAcpmuxActions and harnessSwitch.connect are installed (not right after ready before connect)", () => {
    const src = fs.readFileSync(path.join(ACPMUX, "pane/paneSnapshot.ts"), "utf8");
    const connectIdx = src.indexOf("await AcpmuxDirectClient.connect(");
    const actionsIdx = src.indexOf("window.cmuxAcpmuxActions = {");
    const switchConnectIdx = src.indexOf("harnessSwitch.connect(switchPort);");
    const flushMatches = [...src.matchAll(/pendingSubmits\.current\.splice\(0\)/g)].map((m) => m.index ?? -1);

    expect(connectIdx).toBeGreaterThan(0);
    expect(actionsIdx).toBeGreaterThan(connectIdx);
    expect(switchConnectIdx).toBeGreaterThan(actionsIdx);
    expect(flushMatches.length).toBeGreaterThan(0);
    // No flush may run before `setNewTab` / `paneSends.noAcpmux` or before `connect` on the direct path.
    const setNewTabIdx = src.indexOf("if (!reconnect && !earlyNewTab.current) setNewTab(");
    for (const idx of flushMatches) {
      expect(idx).toBeGreaterThan(setNewTabIdx);
    }
    // There must be a flush after `harnessSwitch.connect(switchPort);`.
    expect(flushMatches.some((idx) => idx > switchConnectIdx)).toBe(true);
  });

  test("App.tsx withSubmitAfterHandshake gates on client submit readiness, preserves premounted transcript, and transfers focus on chat view unpark", () => {
    const appSrc = fs.readFileSync(path.join(ACPMUX, "App.tsx"), "utf8");
    // `whenHandshaken` must not run submits before `submitsReady` (client actions installed).
    expect(appSrc).toContain("submitsReadyRef");
    // `freshView` must stay false while a New Tab prompt start is handing off into the chat view.
    expect(appSrc).toContain("startingPrompt");
    // Unparking the premounted chat view after `leaveNewTabForStart` transfers focus to the chat composer before paint.
    expect(appSrc).toContain("focusChatAfterNewTabLeave");
  });

  test("NewTabScreen flushes pendingBootSubmit in useLayoutEffect (before paint) so Enter during #nt-boot never flashes hydrated NewTabScreen", () => {
    const screenSrc = fs.readFileSync(path.join(ACPMUX, "newtab/NewTabScreen.tsx"), "utf8");
    const idx = screenSrc.indexOf("if (!pendingBootSubmit) return;");
    expect(idx).toBeGreaterThan(0);
    const before = screenSrc.slice(Math.max(0, idx - 80), idx);
    expect(before).toContain("useLayoutEffect(");
  });
});
