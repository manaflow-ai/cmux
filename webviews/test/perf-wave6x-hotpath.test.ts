import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  forgetAddedRepos,
  readAddedRepos,
  rememberAddedRepo,
  seedAddedRepos,
} from "../src/agent-session/acpmux/addedRepos";
import { BridgeSocket, receiveTransportEvent } from "../src/agent-session/acpmux/bridgeSocket";
import { effectiveArm, rowKeyframes, snapKeyframes, TREE_ARMS } from "../src/agent-session/acpmux/changes/treeMotion";
import { uploadToMachine } from "../src/agent-session/acpmux/cloudUploads";
import {
  notifyHarnessHealthChanged,
  resetHarnessHealthForTests,
  subscribeHarnessHealth,
} from "../src/agent-session/acpmux/harnessHealthStore";
import { keyedAnswer, lettered, needsYouModeCapabilities } from "../src/agent-session/acpmux/needsYou/needsYouModel";
import {
  forgetAppCloudPickForTests,
  rememberCloudPick,
  startedProjectChoices,
} from "../src/agent-session/acpmux/newtab/startedProject";
import {
  approvePlan,
  editPaths,
  observePlanEdit,
  planScopeFromMarkdown,
  resetPlanScopeDriftForTest,
} from "../src/agent-session/acpmux/planScopeDriftStore";
import { nativeSessionInfoDrawn, setNativeSessionInfoHost } from "../src/agent-session/acpmux/session-info/native/host";
import { AppSceneMount } from "../src/apps/scene/appSceneMount";
import { formatSceneDate } from "../src/apps/scene/sceneDate";
import { LiveBook } from "../src/pages/home-channels/live";
import { observeRootAttributes } from "../src/ui/rootAttributeObserver";

const flushMicrotasks = async (turns = 8) => {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
};

describe("Wave 6X runtime hot-path optimizations", () => {
  afterEach(() => {
    resetHarnessHealthForTests();
    resetPlanScopeDriftForTest();
    forgetAddedRepos();
    forgetAppCloudPickForTests();
    setNativeSessionInfoHost(false);
  });

  test("observeRootAttributes caches subscriber snapshots and handles mid-fanout unsubscribe", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>");
    let observerCb: ((records: MutationRecord[]) => void) | undefined;
    class FakeObserver {
      constructor(cb: (records: MutationRecord[]) => void) {
        observerCb = cb;
      }
      observe() {}
      disconnect() {}
    }
    (dom.window as unknown as { MutationObserver: unknown }).MutationObserver = FakeObserver;
    try {
      expect(observeRootAttributes(null, ["data-theme"], () => {})).toBe(
        observeRootAttributes(null, ["data-theme"], () => {}),
      );
      const hits: string[] = [];
      let off2: (() => void) | undefined;
      const off1 = observeRootAttributes(dom.window.document, ["data-theme"], () => {
        hits.push("l1");
        off2?.();
      });
      off2 = observeRootAttributes(dom.window.document, ["data-theme"], () => {
        hits.push("l2");
      });
      const off3 = observeRootAttributes(dom.window.document, ["data-theme"], () => {
        hits.push("l3");
      });
      observerCb?.([{ attributeName: "data-theme" } as MutationRecord]);
      expect(hits).toEqual(["l1", "l3"]);
      observerCb?.([{ attributeName: "data-theme" } as MutationRecord]);
      expect(hits).toEqual(["l1", "l3", "l1", "l3"]);
      off1();
      off3();
    } finally {
      dom.window.close();
    }
  });

  test("needsYouModel short-circuits focused row and caches mode capability objects", () => {
    expect(needsYouModeCapabilities("pinned")).toBe(needsYouModeCapabilities("pinned"));
    expect(needsYouModeCapabilities("off").goToSource).toBe(false);
    expect(
      lettered({
        id: "a1",
        sessionId: "s1",
        kind: "approval",
        permissionId: "p1",
        ask: "Run?",
        answers: [{ id: "allow", label: "Allow", tone: "allow" }],
      } as Parameters<typeof lettered>[0]),
    ).toBe(true);

    const dom = new JSDOM(
      `<!doctype html><div id="panel"><div class="acpmux-needs-you-item" id="r1"><button data-answer-key="y">Y</button></div><div class="acpmux-needs-you-item" id="r2"><button data-answer-key="y">Y2</button></div></div>`,
    );
    try {
      const panel = dom.window.document.getElementById("panel")!;
      const r2 = dom.window.document.getElementById("r2")!;
      const focusedBtn = keyedAnswer(
        { key: "y", metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, target: r2 },
        panel,
      );
      expect(focusedBtn?.textContent).toBe("Y2");
      const fallbackBtn = keyedAnswer(
        { key: "y", metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, target: panel },
        panel,
      );
      expect(fallbackBtn?.textContent).toBe("Y");
    } finally {
      dom.window.close();
    }
  });

  test("harnessHealthStore 0/1/2+ listener fanout with unsubscribe safety", () => {
    const hits: string[] = [];
    notifyHarnessHealthChanged();
    const off1 = subscribeHarnessHealth(() => hits.push("a"));
    notifyHarnessHealthChanged();
    expect(hits).toEqual(["a"]);
    let off3: (() => void) | undefined;
    const off2 = subscribeHarnessHealth(() => {
      hits.push("b");
      off3?.();
    });
    off3 = subscribeHarnessHealth(() => hits.push("c"));
    notifyHarnessHealthChanged();
    expect(hits).toEqual(["a", "a", "b"]);
    off1();
    off2();
  });

  test("planScopeDriftStore empty fast paths and drift detection", () => {
    expect(planScopeFromMarkdown("")).toEqual([]);
    expect(editPaths(null)).toBe(editPaths(undefined));
    approvePlan("s1", "Modify `src/app/main.ts`");
    expect(observePlanEdit("s1", ["src/app/main.ts"])).toBeUndefined();
    const drift = observePlanEdit("s1", ["other/file.ts"]);
    expect(drift?.area).toBe("other/");
  });

  test("sceneDate formatSceneDate timer/relative/offset with default options", () => {
    const base = 1_700_000_000_000;
    expect(formatSceneDate("timer", base + 65_000, base)).toBe("1:05");
    expect(formatSceneDate("relative", base + 125_000, base, { locale: "en-US" })).toContain("2");
    expect(formatSceneDate("offset", base + 120_000, base, { locale: "en-US" })).toContain("+2");
  });

  test("AppSceneMount swallows rejected unmount/dispatch and cleans up cleanly", async () => {
    const calls: string[] = [];
    const client = {
      call: async (method: string) => {
        calls.push(method);
        if (method === "cmux.apps.panels.mount") return { mount_id: "m1" };
        if (method === "cmux.apps.panels.dispatch" || method === "cmux.apps.panels.unmount") {
          throw new Error("boom");
        }
        return {};
      },
      subscribe: async () => () => {},
    } as unknown as ConstructorParameters<typeof AppSceneMount>[0];
    const mount = new AppSceneMount(client, "chatWidget", "demo");
    mount.start();
    await flushMicrotasks();
    expect(mount.id).toBe("m1");
    mount.dispatch("n1", "click");
    mount.stop();
    await flushMicrotasks();
    expect(calls).toEqual(["cmux.apps.panels.mount", "cmux.apps.panels.dispatch", "cmux.apps.panels.unmount"]);
  });

  test("LiveBook 0/1/2+ subscriber fanout and streaming delta application", () => {
    const book = new LiveBook();
    const seen: string[] = [];
    const off1 = book.subscribe(() => seen.push("l1"));
    book.apply([
      {
        type: "step.delta",
        conversation: "c1",
        author: "a1",
        run: "r1",
        step: "talk:0",
        kind: "talk",
        seq: 0,
        text: "hi",
      },
    ]);
    expect(seen).toEqual(["l1"]);
    const off2 = book.subscribe(() => seen.push("l2"));
    book.apply([
      {
        type: "step.delta",
        conversation: "c1",
        author: "a1",
        run: "r1",
        step: "talk:0",
        kind: "talk",
        seq: 1,
        text: "!",
      },
    ]);
    expect(seen).toEqual(["l1", "l1", "l2"]);
    expect(book.get("c1", "a1", "r1")?.steps[0]?.text).toBe("hi!");
    off1();
    off2();
  });

  test("BridgeSocket receive indexed loop, ack swallow, and native host toggle", async () => {
    setNativeSessionInfoHost(true);
    expect(nativeSessionInfoDrawn()).toBe(true);
    setNativeSessionInfoHost(false);
    expect(nativeSessionInfoDrawn()).toBe(false);

    const posted: string[] = [];
    const sock = new BridgeSocket(async (method) => {
      posted.push(method);
      if (method === "transport.open") return { connection: 42 } as never;
      throw new Error("ack ignored");
    });
    await flushMicrotasks();
    const received: string[] = [];
    sock.onmessage = (e) => received.push(e.data);
    receiveTransportEvent({ connection: 42, frames: ['{"ok":1}', '{"ok":2}'], seq: 7 });
    await flushMicrotasks();
    expect(received).toEqual(['{"ok":1}', '{"ok":2}']);
    expect(posted).toContain("transport.ack");
    sock.close();
  });

  test("cloudUploads legacyUpload fallback, startedProject trailing slash fast path, addedRepos, and treeMotion", async () => {
    const file = new File(["hello"], "a.txt", { type: "text/plain" });
    const res = await uploadToMachine([file], async (method) => {
      if (method === "chat.upload.begin") throw Object.assign(new Error("unsupported"), { code: "unsupported" });
      if (method === "chat.upload") return { uploads: [{ path: "/remote/a.txt" }] };
      return {};
    });
    expect(res).toEqual({ paths: ["/remote/a.txt"] });

    rememberCloudPick("/Users/dev/project///");
    expect(startedProjectChoices("/Users/dev/repo")).toEqual(["/Users/dev/repo"]);

    rememberAddedRepo({ fullName: "org/a", private: false }, 100);
    seedAddedRepos([
      { fullName: "org/b", private: true, at: 200 },
      { fullName: "org/a", private: false, at: 50 },
    ]);
    expect(readAddedRepos().map((r) => r.fullName)).toEqual(["org/b", "org/a"]);

    expect(effectiveArm("b", true)).toBe(effectiveArm("b", true));
    expect(effectiveArm("a", true)).toBe(TREE_ARMS.a);
    const snap1 = snapKeyframes(TREE_ARMS.e, "blue");
    const snap2 = snapKeyframes(TREE_ARMS.e, "red");
    expect(snap1.fade.keyframes).toBe(snap2.fade.keyframes);
    const staticFrames = rowKeyframes({ path: "a.ts", top: 0, height: 24 }, [], TREE_ARMS.b, [0, 100]);
    expect(staticFrames).toEqual({ row: null, chevron: null });
  });
});
