import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import type { PageClient } from "../src/pages/shared/pageClient";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const pendingRafs = new Set<ReturnType<typeof setTimeout>>();
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("navigator", dom.window.navigator);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("CustomEvent", dom.window.CustomEvent);
  bind("Event", dom.window.Event);
  bind("localStorage", dom.window.localStorage);
  bind("requestAnimationFrame", (cb: FrameRequestCallback) => {
    const id = setTimeout(() => {
      pendingRafs.delete(id);
      cb(Date.now());
    }, 0);
    pendingRafs.add(id);
    return id as unknown as number;
  });
  bind("cancelAnimationFrame", (id: number) => {
    const handle = id as unknown as ReturnType<typeof setTimeout>;
    pendingRafs.delete(handle);
    clearTimeout(handle);
  });
  return {
    dom,
    saved,
    clearPendingRafs() {
      for (const id of pendingRafs) clearTimeout(id);
      pendingRafs.clear();
    },
  };
}

describe("perf wave 6T hot-path regressions", () => {
  test("EditorFind binary search, newline scan & EMPTY_MATCHES reuse keep exact semantics", async () => {
    const { EditorFind } = await import("../src/pages/editor/editorFind");
    const matches = [
      { startLineNumber: 1, startColumn: 3, endLineNumber: 1, endColumn: 6 },
      { startLineNumber: 2, startColumn: 1, endLineNumber: 2, endColumn: 4 },
      { startLineNumber: 5, startColumn: 8, endLineNumber: 5, endColumn: 11 },
    ];
    let caret = { lineNumber: 2, column: 2 };
    let shownActive = -1;
    let shownMatches: readonly unknown[] = [];
    let replacedCount = 0;

    const find = new EditorFind();
    let hitsA = 0;
    let hitsB = 0;
    // 0-listener path
    find.attach({
      findMatches: () => matches,
      caret: () => caret,
      selectedText: () => "",
      show: (m, active) => {
        shownMatches = m;
        shownActive = active;
      },
      focus: () => {},
      replace: () => {
        replacedCount += 1;
      },
    });
    // 1-listener fast path
    const stopA = find.subscribe(() => {
      hitsA += 1;
    });
    find.showReplace("foo");
    expect(shownActive).toBe(2);
    expect(hitsA).toBe(1);

    // Exact match on caret
    caret = { lineNumber: 2, column: 1 };
    find.setQuery("exact");
    expect(shownActive).toBe(1);

    // Past last match wraps to 0
    caret = { lineNumber: 9, column: 1 };
    find.setQuery("bar");
    expect(shownActive).toBe(0);

    // 2-listener fanout path + multi-line replacement newline scan
    const stopB = find.subscribe(() => {
      hitsB += 1;
    });
    find.setReplacement("line1\nline2");
    find.replace();
    expect(replacedCount).toBe(1);
    expect(shownActive).toBe(2);
    expect(hitsB).toBe(2);

    // Single-line replacement (0 newlines) advances column cleanly
    find.setReplacement("abc");
    find.replace();
    expect(replacedCount).toBe(2);

    // hide reuses EMPTY_MATCHES
    const closedMatches = find.getState().matches;
    find.hide();
    expect(find.getState().matches).toHaveLength(0);
    expect(shownMatches).toBe(find.getState().matches);
    expect(closedMatches).not.toBe(find.getState().matches);
    stopA();
    stopB();
  });

  test("DiffFontZoom skips redundant CSS writes and notifies 0/1/2+ listeners", async () => {
    const { DiffFontZoom } = await import("../src/diff-viewer/fontZoom");
    let propWrites = 0;
    const zoomRoot = {
      style: {
        setProperty: () => {
          propWrites += 1;
        },
      },
    };
    const zoom = new DiffFontZoom(zoomRoot, null, () => 1);
    expect(propWrites).toBe(2);

    // 0-listener refresh (unchanged size => 0 DOM writes)
    zoom.refresh();
    expect(propWrites).toBe(2);

    // 1-listener fast path
    let hitsA = 0;
    let hitsB = 0;
    const stopA = zoom.subscribe(() => {
      hitsA += 1;
    });
    zoom.refresh();
    expect(propWrites).toBe(2);
    expect(hitsA).toBe(1);

    zoom.run("zoomIn");
    expect(propWrites).toBe(4);
    expect(hitsA).toBe(2);

    // 2-listener path + clamped zoomIn at max skips redundant DOM writes
    const stopB = zoom.subscribe(() => {
      hitsB += 1;
    });
    for (let i = 0; i < 30; i += 1) zoom.run("zoomIn");
    const writesAtMax = propWrites;
    zoom.run("zoomIn");
    expect(propWrites).toBe(writesAtMax);
    expect(hitsB).toBeGreaterThan(0);

    stopA();
    stopB();
  });

  test("Markdown Outline, LinkOverlays, PullRequestActionView, and placement/preview stores notify 0/1/2+ listeners", async () => {
    const env = setupDom();
    try {
      const [
        overlaysMod,
        outlineMod,
        prActionMod,
        turnActionsMod,
        trayPlacementMod,
        sidebarPreviewMod,
        subagentPanesMod,
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/markdown/overlays"),
          import("../src/pages/markdown/outline"),
          import("../src/agent-session/acpmux/header/pullRequestActionView"),
          import("../src/agent-session/acpmux/turnActionsPlacement"),
          import("../src/agent-session/acpmux/subagents/subagentTrayPlacement"),
          import("../src/agent-session/acpmux/sidebarPreview"),
          import("../src/agent-session/acpmux/subagents/subagentPanes"),
        ]),
      );

      // Outline heading keys fast paths (0, 1, duplicate slugs) + NOOP attach + 0/1/2+ listeners
      expect(outlineMod.outlineHeadingKeys([])).toEqual([]);
      expect(outlineMod.outlineHeadingKeys([{ slug: "intro", text: "Intro", level: 1, pos: 0 }])).toEqual(["intro"]);
      expect(
        outlineMod.outlineHeadingKeys([
          { slug: "dup", text: "Dup", level: 2, pos: 0 },
          { slug: "dup", text: "Dup", level: 2, pos: 10 },
        ]),
      ).toEqual(["dup", "dup\u00001"]);

      const outline = new outlineMod.Outline({
        element: () => null,
        scroller: () => null,
        go: () => {},
      });
      const detach1 = outline.attach();
      const detach2 = outline.attach();
      expect(detach1).toBe(detach2);
      detach1();
      let outA = 0;
      let outB = 0;
      const stopOutA = outline.subscribe(() => {
        outA += 1;
      });
      outline.setHeadings([{ slug: "intro", text: "Intro", level: 1, pos: 0 }]);
      expect(outA).toBe(1);
      const stopOutB = outline.subscribe(() => {
        outB += 1;
      });
      outline.setHeadings([{ slug: "next", text: "Next", level: 1, pos: 5 }]);
      expect(outA).toBe(2);
      expect(outB).toBe(1);
      stopOutA();
      stopOutB();

      // LinkOverlays 0/1/2+ listeners
      const overlays = new overlaysMod.LinkOverlays();
      overlays.setBubble({ id: 1 } as never);
      let ovA = 0;
      let ovB = 0;
      const stopOvA = overlays.subscribe(() => {
        ovA += 1;
      });
      overlays.setBubble(null);
      expect(ovA).toBe(1);
      const stopOvB = overlays.subscribe(() => {
        ovB += 1;
      });
      overlays.setBubble({ id: 2 } as never);
      expect(ovA).toBe(2);
      expect(ovB).toBe(1);
      overlays.setBubble(null);
      stopOvA();
      stopOvB();

      // PullRequestActionView 0/1/2+ listeners
      const prView = new prActionMod.PullRequestActionView();
      prView.activate();
      let prA = 0;
      let prB = 0;
      const stopPrA = prView.subscribe(() => {
        prA += 1;
      });
      prView.activate();
      expect(prA).toBe(1);
      const stopPrB = prView.subscribe(() => {
        prB += 1;
      });
      prView.activate();
      expect(prA).toBe(2);
      expect(prB).toBe(1);
      prView.dispose();
      stopPrA();
      stopPrB();

      // Placement/preview stores + subagentPanes backToOpeningChat
      turnActionsMod.configureTurnActionsPlacement("right");
      turnActionsMod.configureTurnActionsPlacement("left");
      trayPlacementMod.configureSubagentTrayPlacement("after-latest-message");
      trayPlacementMod.configureSubagentTrayPlacement("tray");
      sidebarPreviewMod.configureSidebarPreviewVariant("quiet");
      sidebarPreviewMod.configureSidebarPreviewVariant(undefined);

      let seenParams: Record<string, unknown> | undefined;
      const ok = await subagentPanesMod.backToOpeningChat(async (_method, params) => {
        seenParams = params;
        return { back: true };
      });
      expect(ok).toBe(true);
      expect(seenParams).toEqual({});
    } finally {
      env.clearPendingRafs();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("promptUploadState, incomingOpened, agents Unicode, pagePopupHost, ArtifactsStore, IssuesStore, and TipController", async () => {
    const env = setupDom();
    try {
      const [
        promptUploadMod,
        incomingOpenedMod,
        agentsMod,
        popupHostMod,
        artifactsMod,
        issuesMod,
        tipControllerMod,
        nativeLoaderMod,
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/promptUploadState"),
          import("../src/agent-session/acpmux/conversation/incomingOpened"),
          import("../src/agent-session/acpmux/agents"),
          import("../src/pages/shared/pagePopupHost"),
          import("../src/pages/artifacts/store"),
          import("../src/pages/github/issuesStore"),
          import("../src/ui/featureTips/controller"),
          import("../src/agent-session/acpmux/session-info/native/nativeSessionInfoLoader"),
        ]),
      );

      // 1. promptUploadState single-listener & multi-listener delivery + cleanup
      const upload1 = promptUploadMod.finishedPromptUpload(
        "tok-single",
        10,
        async () => {
          promptUploadMod.receivePromptUploadState({
            token: "tok-single",
            state: "finished",
            uploadId: "up-1",
            size: 10,
          });
        },
        async () => ({ token: "tok-single", state: "uploading", size: 10 }),
      );
      expect(await upload1).toEqual({ uploadId: "up-1", size: 10, offset: 10 });

      const multiA = promptUploadMod.finishedPromptUpload(
        "tok-multi",
        20,
        async () => {},
        async () => ({ token: "tok-multi", state: "uploading", size: 20 }),
      );
      const multiB = promptUploadMod.finishedPromptUpload(
        "tok-multi",
        20,
        async () => {
          promptUploadMod.receivePromptUploadState({
            token: "tok-multi",
            state: "finished",
            uploadId: "up-2",
            size: 20,
          });
        },
        async () => ({ token: "tok-multi", state: "uploading", size: 20 }),
      );
      expect(await Promise.all([multiA, multiB])).toEqual([
        { uploadId: "up-2", size: 20, offset: 20 },
        { uploadId: "up-2", size: 20, offset: 20 },
      ]);
      // Unknown token is a no-op
      promptUploadMod.receivePromptUploadState({ token: "tok-missing", state: "finished", uploadId: "x", size: 1 });

      // 2. incomingOpened with and without \u0000 separator
      incomingOpenedMod.setMessageOpened("s1", "row-1\u0000thread-1", true);
      expect(incomingOpenedMod.messageOpened("s1", "row-1\u0000thread-1")).toBe(true);
      incomingOpenedMod.setMessageOpened("s1", "row-1\u0000thread-1", false);
      expect(incomingOpenedMod.messageOpened("s1", "row-1\u0000thread-1")).toBe(false);
      incomingOpenedMod.setMessageOpened("s1", "plain-row", true);
      expect(incomingOpenedMod.messageOpened("s1", "plain-row")).toBe(true);
      incomingOpenedMod.setMessageOpened("s1", "plain-row", false);
      expect(incomingOpenedMod.messageOpened("s1", "plain-row")).toBe(false);

      // 3. agents Unicode titleCase fallback (including leading/repeated separators)
      expect(agentsMod.agentDisplayName("über-agent")).toBe("Über Agent");
      expect(agentsMod.agentDisplayName("--café__bot--")).toBe("Café Bot");
      expect(agentsMod.agentDisplayName("custom-alpha_beta")).toBe("Custom Alpha Beta");

      // 4. pagePopupHost single-listener, multi-listener, and cached-host reuse
      let pushPopup: ((event: unknown) => void) | undefined;
      const fakePopupClient = {
        call: async () => undefined,
        subscribe: async (_topic: string, handler: (event: unknown) => void) => {
          pushPopup = handler;
          return () => {};
        },
      } as unknown as PageClient;
      const host = popupHostMod.pagePopupHost(fakePopupClient);
      expect(popupHostMod.pagePopupHost(fakePopupClient)).toBe(host);
      expect(pushPopup).toBeDefined();
      // 0 listeners
      pushPopup?.({ id: "p0", kind: "dismissed" });

      // 5. ArtifactsStore 0/1/2+ listeners + error keep-vs-drop + EMPTY_TREE_PARAMS
      const artifactsClient = {
        call: async (method: string) => {
          if (method.endsWith("tree")) {
            return { sha: "sha-1", entries: [{ type: "blob", path: "a.md" }] };
          }
          if (method.endsWith("file")) {
            return { path: "a.md", text: "hello" };
          }
          if (method.endsWith("history")) {
            return { commits: [] };
          }
          return undefined;
        },
        subscribe: async () => () => {},
      } as unknown as PageClient;
      const artifacts = new artifactsMod.ArtifactsStore(artifactsClient);
      let artA = 0;
      let artB = 0;
      const stopArtA = artifacts.subscribe(() => {
        artA += 1;
      });
      await artifacts.start();
      expect(artifacts.getSnapshot().status).toBe("ready");
      expect(artifacts.getSnapshot().paths).toEqual(["a.md"]);
      expect(artA).toBeGreaterThan(0);
      const stopArtB = artifacts.subscribe(() => {
        artB += 1;
      });
      await artifacts.start();
      expect(artB).toBeGreaterThan(0);
      stopArtA();
      stopArtB();

      // 6. IssuesStore 0/1/2+ listeners + openOnGitHub SWALLOW + stop()
      let rejectedOpen = false;
      const issuesClient = {
        call: async (method: string) => {
          if (method.includes("openIn")) {
            rejectedOpen = true;
            throw new Error("boom");
          }
          return { issues: [] };
        },
        subscribe: async () => () => {},
      } as unknown as PageClient;
      const issues = new issuesMod.IssuesStore(
        issuesClient,
        () => {},
        () => false,
      );
      let issA = 0;
      let issB = 0;
      const stopIssA = issues.subscribe(() => {
        issA += 1;
      });
      await issues.route("#/issues?repo=manaflow-ai%2Fcmux");
      expect(issA).toBeGreaterThan(0);
      const stopIssB = issues.subscribe(() => {
        issB += 1;
      });
      await issues.ask();
      expect(issB).toBeGreaterThan(0);
      issues.openOnGitHub("https://github.com/manaflow-ai/cmux/issues");
      expect(rejectedOpen).toBe(true);
      issues.stop();
      stopIssA();
      stopIssB();

      // 7. createTipController hoisted listeners, asElement on text node, and clean stop()
      const btn = env.dom.window.document.createElement("button");
      btn.setAttribute("data-tip-target", "yes");
      const textNode = env.dom.window.document.createTextNode("Click me");
      btn.appendChild(textNode);
      env.dom.window.document.body.appendChild(btn);

      const writes: Array<[string, string]> = [];
      const controller = tipControllerMod.createTipController({
        tips: [{ id: "t1", anchor: "a1", title: "Tip", body: "Body", feature: "feat1" }],
        anchors: { a1: { selector: "[data-tip-target]", feature: "feat1", side: "bottom" } },
        host: {
          read: async () => ({ records: {}, used: new Set() }),
          claim: async () => false,
          write: async (id, record) => {
            writes.push([id, record]);
          },
        },
        doc: env.dom.window.document as unknown as Document,
        typing: () => false,
        onChange: () => {},
        now: () => 1_000,
        setTimer: () => 1,
        clearTimer: () => {},
        overlayOpen: () => false,
        focused: () => true,
      });
      await controller.start();
      // Click originating on textNode exercises asNode + asElement parentElement fallback
      textNode.dispatchEvent(new env.dom.window.Event("click", { bubbles: true }));
      expect(writes).toEqual([["t1", "used"]]);
      controller.stop();

      // 8. nativeSessionInfoLoader subscribe/unsubscribe smoke
      const unsubLoader = nativeLoaderMod.subscribe(() => {});
      unsubLoader();
    } finally {
      env.clearPendingRafs();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
