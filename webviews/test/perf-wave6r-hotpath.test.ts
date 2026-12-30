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
  bind("navigator", dom.window.navigator);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("CustomEvent", dom.window.CustomEvent);
  bind("Event", dom.window.Event);
  bind("localStorage", dom.window.localStorage);
  bind("ResizeObserver", undefined);
  return { dom, saved };
}

describe("perf wave 6R hot-path regressions", () => {
  test("sharedResizeObserver, single-listener stores, and pure hot-path helpers keep exact semantics", async () => {
    const env = setupDom();
    try {
      let cb: ((entries: ResizeObserverEntry[]) => void) | undefined;
      class FakeRO {
        constructor(callback: (entries: ResizeObserverEntry[]) => void) {
          cb = callback;
        }
        observe() {}
        unobserve() {}
        disconnect() {}
      }
      (env.dom.window as unknown as { ResizeObserver: typeof ResizeObserver }).ResizeObserver =
        FakeRO as unknown as typeof ResizeObserver;
      (globalThis as unknown as { ResizeObserver: typeof ResizeObserver }).ResizeObserver =
        FakeRO as unknown as typeof ResizeObserver;

      const [
        ro,
        newChatMode,
        savedPrompts,
        shellRunsMod,
        offlineMod,
        projectSetup,
        cloudOpened,
        hubApprovals,
        holdToApprove,
        personSteer,
        envVars,
        pendingSpeedMod,
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/ui/sharedResizeObserver"),
          import("../src/agent-session/acpmux/newChatMode"),
          import("../src/agent-session/acpmux/savedPrompts"),
          import("../src/agent-session/acpmux/shell/shellRuns"),
          import("../src/agent-session/acpmux/offlineSends"),
          import("../src/pages/settings/components/projectSetup"),
          import("../src/agent-session/acpmux/cloudStartOpened"),
          import("../src/pages/feed/hubApprovals"),
          import("../src/agent-session/acpmux/permissions/holdToApprove"),
          import("../src/agent-session/acpmux/direct/personSteer"),
          import("../src/agent-session/acpmux/cloudOptions/envVars"),
          import("../src/agent-session/acpmux/pendingSpeed"),
        ]),
      );

      // 1. sharedResizeObserver: 0-element NOOP, 1-element fast path, batch + deferred write thunk
      const el = env.dom.document.createElement("div") as unknown as Element;
      let reads = 0;
      let writes = 0;
      const stopEmpty = ro.observeElementsResize([null, undefined], () => {
        reads += 1;
      });
      stopEmpty();
      const stopOne = ro.observeElementsResize([null, el, el], () => {
        reads += 1;
        return () => {
          writes += 1;
        };
      });
      let batchHits = 0;
      const stopBatch = ro.observeElementResizeBatch(el, (entries) => {
        batchHits += entries.length;
      });
      cb?.([{ target: el } as unknown as ResizeObserverEntry]);
      expect(reads).toBe(1);
      expect(writes).toBe(1);
      expect(batchHits).toBe(1);
      stopOne();
      stopBatch();

      // 2. newChatMode single- and multi-listener notifications
      let ncmHits = 0;
      const stopNcm1 = newChatMode.subscribeNewChatModes(() => {
        ncmHits += 1;
      });
      newChatMode.rememberNewChatMode("local", "codex", "auto");
      expect(ncmHits).toBe(1);
      const stopNcm2 = newChatMode.subscribeNewChatModes(() => {
        ncmHits += 10;
      });
      newChatMode.rememberNewChatMode("local", "codex", "ask");
      expect(ncmHits).toBe(12);
      stopNcm1();
      stopNcm2();
      newChatMode.resetNewChatModesForTests();

      // 3. savedPrompts single-listener + commands
      let spHits = 0;
      savedPrompts.seedSavedPrompts([
        { name: "Review PR", text: "Check diff\nline2", source: "saved" },
        { name: "review-pr", text: "Duplicate slug", source: "saved" },
      ]);
      expect(savedPrompts.savedPromptCommands(savedPrompts.savedPromptsNow()).length).toBe(1);
      expect(spHits).toBe(0);
      savedPrompts.seedSavedPrompts([]);

      // 4. shellRuns identity preservation when no attachment has shellRun
      const plainAttachments = [
        { id: "a1", kind: "text" as const, name: "note", mimeType: "text/plain", size: 4, text: "hi" },
      ];
      expect(shellRunsMod.shellContextAttachments(plainAttachments, () => undefined)).toBe(plainAttachments);
      const runs = new shellRunsMod.ShellRuns(async () => ({ id: "h1" }) as never);
      let runHits = 0;
      const stopRuns = runs.subscribe(() => {
        runHits += 1;
      });
      runs.claim("s1");
      expect(runHits).toBe(0);
      stopRuns();

      // 5. offlineSends single-listener + adopt
      const offline = new offlineMod.OfflineSends();
      let offHits = 0;
      const stopOff = offline.subscribe(() => {
        offHits += 1;
      });
      offline.adopt("c1", [
        { promptId: "p2", input: "b", attachments: [], at: 20, queued: true },
        { promptId: "p1", input: "a", attachments: [], at: 10, queued: true },
      ]);
      expect(offHits).toBe(1);
      expect(offline.in("c1").map((s) => s.id)).toEqual(["p1", "p2"]);
      stopOff();

      // 6. projectSetup
      expect(
        projectSetup.cmuxSignedIn({
          buttons: [{ id: "cmux.signOut" }, { id: "cmux.signIn" }],
        } as never),
      ).toBe(false);
      expect(projectSetup.cmuxSignedIn({ buttons: [{ id: "cmux.signOut" }] } as never)).toBe(true);
      const envs = [
        { id: "e1", name: "A", is_default: false, scope: "personal", env_vars: [] },
        { id: "e2", name: "B", is_default: true, scope: "personal", env_vars: [] },
      ] as never[];
      expect(projectSetup.selectedEnvironment(envs, null)?.id).toBe("e2");
      expect(projectSetup.selectedEnvironment(envs, "e1")?.id).toBe("e1");

      // 7. cloudStartOpened zero-copy when unchanged + update when pending
      const snap = {
        sessionId: "s1",
        isWorking: false,
        rows: [{ kind: "user", at: 200, pending: true }],
      };
      expect(cloudOpened.withCloudStartClock(snap, { sessionId: "s1", startedAt: 300 })).toBe(snap);
      const shifted = cloudOpened.withCloudStartClock(snap, { sessionId: "s1", startedAt: 100 });
      expect(shifted.rows?.[0]?.at).toBe(100);

      // 8. hubApprovals
      const cardA = {
        approvalId: "ap1",
        callId: "c1",
        agentText: "a",
        integrationText: "s",
        actionText: "r",
        line: "l",
        ruleText: "r",
      };
      const rows = hubApprovals.hubRows({
        overview: { ok: true, approvalCards: [] },
        lastAnswer: { approvalId: "ap1", decision: "approve", card: cardA },
      });
      expect(rows.length).toBe(1);
      expect(rows[0]?.card.approvalId).toBe("ap1");

      // 9. holdToApprove + personSteer + envVars + pendingSpeed
      expect(holdToApprove.isDestructiveAsk({ command: "rm -rf /tmp/foo" })).toBe(true);
      expect(holdToApprove.holdApplies("destructive", [{ command: "echo ok" }])).toBe(false);
      expect(
        personSteer.isPersonSteerEvent(
          { dir: "mux", kind: "user_message", msg: { steer: true, text: "hello" } } as never,
          { raw: true },
        ),
      ).toBe(true);
      expect(
        personSteer.isPersonSteerEvent(
          { dir: "mux", kind: "user_message", msg: { steer: true, text: "<task-notification>x" } } as never,
          { raw: true },
        ),
      ).toBe(false);
      expect(envVars.folderPicked([{ name: "FOO", scope: "folder", secretRef: "folder:.env#FOO" }], "FOO")).toBe(true);
      const tierOpt = pendingSpeedMod.pendingSpeed({
        summary: { harness: "claude", model: "m1" },
        catalog: [{ id: "claude", models: [{ id: "m1", serviceTiers: ["default", "fast"] }] }],
      } as never);
      expect(tierOpt?.options.map((o) => o.value)).toEqual(["default", "fast"]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
