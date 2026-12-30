import { afterEach, describe, expect, test } from "bun:test";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import { JSDOM } from "jsdom";
import { waitForCloudSignIn } from "../src/agent-session/acpmux/cloudSignIn";
import { mentionChipsPlugin, mentionRanges } from "../src/agent-session/acpmux/composer/mentionChips";
import { watchOutputViewport } from "../src/agent-session/acpmux/conversation/outputViewport";
import {
  publishSentNow,
  sentNowListeners,
  sentNowState,
  takeBackSteer,
} from "../src/agent-session/acpmux/conversation/pendingSteerModel";
import {
  clearHarnessSetup,
  getHarnessSetup,
  resetHarnessSetupForTests,
} from "../src/agent-session/acpmux/harnessSetup";
import {
  indexHealthRows,
  selectPostOnboardingRows,
} from "../src/agent-session/acpmux/newtab/postOnboardingAgentsModel";
import { sameProjectPalettePage } from "../src/agent-session/acpmux/projectPaletteHost";
import { nestedEnvDirectoriesFromFiles, readDirectoryEnvVars } from "../src/pages/cloud/environmentDirectories";
import { StatusStore } from "../src/pages/editor/EditorPage";
import { LinkRouter } from "../src/pages/markdown/linkRouter";
import { watchPreventedWheels } from "../src/swipeNavigation/install";

const mentionSchema = new Schema({
  nodes: {
    doc: { content: "block+" },
    paragraph: { group: "block", content: "inline*" },
    text: { group: "inline" },
  },
  marks: { inlineCode: { code: true } },
});

describe("Wave 6Z runtime hot-path optimizations", () => {
  afterEach(() => {
    sentNowListeners.clear();
    resetHarnessSetupForTests();
  });

  test("StatusStore and pendingSteerModel 0/1/2+ subscriber fanout with unsubscribe safety", async () => {
    const status = new StatusStore();
    const hits: string[] = [];
    let off2: (() => void) | undefined;
    const off1 = status.subscribe(() => {
      hits.push("s1");
      off2?.();
    });
    off2 = status.subscribe(() => hits.push("s2"));
    const off3 = status.subscribe(() => hits.push("s3"));
    status.set({
      line: 1,
      column: 2,
      insertSpaces: true,
      tabSize: 2,
      bom: false,
      eol: "LF",
      language: "ts",
      languageName: "TypeScript",
      highlighted: true,
      selections: 1,
      large: false,
    });
    expect(hits).toEqual(["s1", "s3"]);
    status.set(null);
    expect(hits).toEqual(["s1", "s3", "s1", "s3"]);
    off1();
    off3();

    const steerHits: string[] = [];
    const l1 = () => {
      steerHits.push("a");
      sentNowListeners.delete(l2);
    };
    const l2 = () => steerHits.push("b");
    const l3 = () => steerHits.push("c");
    sentNowListeners.add(l1);
    sentNowListeners.add(l2);
    sentNowListeners.add(l3);
    publishSentNow({ ...sentNowState });
    expect(steerHits).toEqual(["a", "c"]);

    const res = await takeBackSteer(
      { id: "r1", kind: "user", steer: "waiting", steerPromptId: "p1", text: "hi" } as Parameters<
        typeof takeBackSteer
      >[0],
      {
        withdraw: async () => {
          throw new Error("rpc fail");
        },
        attachments: async () => [],
        restore: () => {},
      },
    );
    expect(res).toBe("failed");
  });

  test("mentionChipsPlugin single-step transaction fast path and empty block skip", () => {
    expect(mentionRanges("plain text without at")).toEqual([]);
    expect(mentionRanges("check @src/app.ts.")).toEqual([[6, 17]]);

    const doc = mentionSchema.node("doc", null, [
      mentionSchema.node("paragraph"),
      mentionSchema.node("paragraph", null, [mentionSchema.text("hello @src/index.ts")]),
    ]);
    const plugin = mentionChipsPlugin();
    const state = EditorState.create({ schema: mentionSchema, doc, plugins: [plugin] });
    const tr = state.tr.insertText(" world", state.doc.content.size - 1);
    const next = state.apply(tr);
    expect(next.doc.textContent).toContain("@src/index.ts world");
  });

  test("environmentDirectories empty/indexed lookup and postOnboardingAgentsModel fast paths", () => {
    expect(nestedEnvDirectoriesFromFiles(undefined)).toEqual([]);
    expect(nestedEnvDirectoriesFromFiles([])).toEqual([]);
    expect(nestedEnvDirectoriesFromFiles([{ path: "apps/web/.env", content: "A=1" }])).toEqual(["apps/web"]);
    expect(readDirectoryEnvVars([{ path: "apps/web/.env", content: "A=1\nB=2" }], "apps/web")).toEqual([
      { name: "A", value: "1" },
      { name: "B", value: "2" },
    ]);
    expect(readDirectoryEnvVars([], "apps/web")).toEqual([]);

    expect(indexHealthRows(undefined)).toEqual({});
    const indexed = indexHealthRows([{ id: "claude", verdict: "ready" }]);
    expect(indexed.claude?.id).toBe("claude");
    const rows = selectPostOnboardingRows([
      { harness: "claude", name: "Claude Code", mark: "claude", status: "ready" },
    ]);
    expect(rows.length).toBeGreaterThanOrEqual(1);
    expect(rows[0]!.harness).toBe("claude");
  });

  test("outputViewport single-entry ResizeObserver fast path and swipeNavigation listener cleanup", () => {
    const dom = new JSDOM("<!doctype html><div id='out'><pre>hi</pre></div>");
    let resizeCb: ((entries: ResizeObserverEntry[]) => void) | undefined;
    class FakeRO {
      constructor(cb: (entries: ResizeObserverEntry[]) => void) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver = FakeRO;
    try {
      const node = dom.window.document.getElementById("out") as HTMLElement;
      const seen: boolean[] = [];
      const stop = watchOutputViewport(node, (overflow) => seen.push(overflow));
      resizeCb?.([{ target: node } as unknown as ResizeObserverEntry]);
      expect(seen).toEqual([false]);
      stop();

      const stopWheel = watchPreventedWheels(dom.window as unknown as Window, () => {});
      stopWheel();
    } finally {
      dom.window.close();
    }
  });

  test("cloudSignIn cancel swallow, LinkRouter external swallow, harnessSetup, and projectPaletteHost", async () => {
    const cancelled: unknown[] = [];
    const wait = waitForCloudSignIn(async (method, params) => {
      if (method === "cloud.signInCancel") {
        cancelled.push(params);
        throw new Error("ignored");
      }
      return new Promise(() => {});
    }, "k1");
    wait.withdraw();
    expect(await wait.ended).toEqual({ ok: false, code: "cloud_sign_in_cancelled" });
    expect(cancelled).toEqual([{}]);

    const calls: string[] = [];
    const router = new LinkRouter({
      store: {
        getState: () =>
          ({ config: { path: "/doc.md" } }) as ReturnType<
            ConstructorParameters<typeof LinkRouter>[0]["store"]["getState"]
          >,
        navigate: async () => null,
        go: async () => null,
        reload: async () => false,
      },
      client: {
        call: async (op: string) => {
          calls.push(op);
          throw new Error("open failed");
        },
      } as unknown as ConstructorParameters<typeof LinkRouter>[0]["client"],
      resolver: { get: () => undefined },
      scrollToAnchor: () => false,
      scroll: { get: () => 0, set: () => {} },
    });
    await router.follow("https://example.com");
    expect(calls.length).toBe(1);

    clearHarnessSetup();
    expect(getHarnessSetup()).toBeUndefined();
    expect(
      sameProjectPalettePage(
        { page: "add", title: "Add", placeholder: "", query: "", rows: [] },
        { page: "add", title: "Add", placeholder: "", query: "", rows: [] },
      ),
    ).toBe(true);
  });
});
