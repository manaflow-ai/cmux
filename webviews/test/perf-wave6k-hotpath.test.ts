import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("perf wave 6K hot-path parity", () => {
  test("folderTrust readTrust and lostPrompt promptResendNotice/resendRefusalError preserve exact key omission", async () => {
    const env = setupDom();
    try {
      const [trustMod, lostMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/folderTrust"),
          import("../src/agent-session/acpmux/lostPrompt"),
        ]),
      );
      const minimal = trustMod.readTrust({ cwd: "/repo", level: "trusted" });
      expect(minimal).toEqual({ cwd: "/repo", level: "trusted" });
      expect("harnesses" in minimal!).toBe(false);
      expect("repo" in minimal!).toBe(false);

      const full = trustMod.readTrust({
        cwd: "/repo/wt",
        level: "trusted",
        harnesses: { claude: "trusted", codex: "unknown" },
        decided: true,
        auto: "root",
        via: "/repo",
        family: "claude",
        repo: { root: "/repo", worktree: true },
      });
      expect(full).toEqual({
        cwd: "/repo/wt",
        level: "trusted",
        harnesses: { claude: "trusted", codex: "unknown" },
        decided: true,
        auto: "root",
        via: "/repo",
        family: "claude",
        repo: { root: "/repo", worktree: true },
      });

      const notice = lostMod.promptResendNotice({
        sessionId: "s1",
        promptId: "p1",
        state: "refused",
        attempt: 2,
        code: "E_DENY",
        reason: "policy",
        message: "blocked",
      });
      expect(notice).toEqual({
        sessionId: "s1",
        promptId: "p1",
        state: "refused",
        attempt: 2,
        code: "E_DENY",
        reason: "policy",
        message: "blocked",
      });
      expect("retryInMs" in notice!).toBe(false);

      const err = lostMod.resendRefusalError(notice!);
      expect(err.message).toBe("blocked");
      expect(err.code).toBe("E_DENY");
      expect(err.reason).toBe("policy");

      const plainErr = lostMod.resendRefusalError({ sessionId: "s1", promptId: "p2", state: "refused", attempt: 1 });
      expect("code" in plainErr).toBe(false);
      expect("reason" in plainErr).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("sceneStyle, pasteMarks, btwNotes, and cloudPreviewPorts preserve exact hot-path semantics", async () => {
    const env = setupDom();
    try {
      const [sceneMod, pasteMod, btwMod, portsMod, orderMod] = await importWithDom(() =>
        Promise.all([
          import("../src/apps/scene/sceneStyle"),
          import("../src/agent-session/acpmux/composer/pasteMarks"),
          import("../src/agent-session/acpmux/aside/btwNotes"),
          import("../src/agent-session/acpmux/cloudPreviewPorts"),
          import("../src/agent-session/acpmux/modelPickerOrder"),
        ]),
      );

      expect(sceneMod.sceneRecord(null)).toBe(sceneMod.sceneRecord(undefined));
      expect(sceneMod.sceneTypeStyle("unknown-role")).toBe(sceneMod.sceneTypeStyle("body"));
      const ts = sceneMod.textStyle({ font: "body", weight: "bold", fontDesign: "monospaced" });
      expect(ts.fontWeight).toBe(700);
      expect(ts.fontFamily).toBe("var(--cmux-app-scene-font-monospaced)");

      const agentPaste = "From: agent\nTrace-ID: abc-123\nHello from peer";
      const capped = Array.from({ length: pasteMod.REMEMBERED_PASTES }, (_, i) => `old-${i}`);
      const nextPastes = pasteMod.remember(capped, agentPaste);
      expect(nextPastes).toHaveLength(pasteMod.REMEMBERED_PASTES);
      expect(nextPastes[0]).toBe("old-1");
      expect(nextPastes[nextPastes.length - 1]).toBe(agentPaste);

      const marked = pasteMod.markPastes({ text: `Check: ${agentPaste}`, attachments: [] }, [agentPaste]);
      expect(marked.attachments).toHaveLength(1);
      expect(marked.attachments[0]?.inline).toBe(true);

      const btw = new btwMod.BtwNotes();
      let btwCalls = 0;
      const stopBtw = btw.subscribe(() => {
        btwCalls += 1;
      });
      btw.ask("s1", "q?", undefined, async () => "ans");
      await Promise.resolve();
      await Promise.resolve();
      expect(btwCalls).toBeGreaterThanOrEqual(2);
      stopBtw();

      portsMod.resetCloudPreviewPorts();
      let portCalls = 0;
      const stopPorts = portsMod.subscribeCloudPreviewPorts(() => {
        portCalls += 1;
      }, "v1");
      portsMod.setCloudPreviewContext({ machineID: "m1", sessionId: "s1", turnId: "t1", active: true }, "v1");
      expect(portsMod.addCloudPreviewPort({ port: 3000, process: "vite" }, "v1")).toBe(true);
      expect(portsMod.cloudPreviewPorts("v1")).toEqual([{ port: 3000, process: "vite" }]);
      expect(portCalls).toBeGreaterThanOrEqual(2);
      stopPorts();
      portsMod.resetCloudPreviewPorts();

      expect(orderMod.droppedOrder([], ["claude", "codex", "gemini"], "gemini", 0)).toEqual([
        "gemini",
        "claude",
        "codex",
      ]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
