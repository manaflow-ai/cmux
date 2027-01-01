import { describe, expect, test } from "bun:test";
import { galleryItems, viewerImages, type GalleryItem } from "../src/agent-session/acpmux/summary/chatGallery";
import { judgeMotion, type JudgeDeclaration, type JudgeFrame, type JudgeSample } from "../src/layout/motionJudge";
import { chiefOf, isTakenOver, managerDrivingUntil, takeOverManaged } from "../src/agent-session/acpmux/managedBy";
import { fromDetail, listCatalog, listInstalled, listUpdates } from "../src/pages/apps/wire";
import { distinctSwatches } from "../src/pages/settings/accentChoices";
import { readTurnShots, shotTurnId } from "../src/agent-session/acpmux/turnChanges/turnShots";
import { collectMemberIds } from "../src/pages/settings/components/modelStackActions";
import { EnvironmentStore } from "../src/pages/cloud/environmentStore";
import {
  attentionTabs,
  parseAttentionTabs,
  setAttentionTabs,
} from "../src/agent-session/acpmux/needsYou/attentionTabs";
import { replayTimeline } from "../src/agent-session/acpmux/replay/timeline";
import { replyFromPage, turnPreviewParams } from "../src/agent-session/acpmux/direct/turnPreviews";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { CloudEnvironment, EnvironmentClient } from "../src/pages/cloud/environmentModel";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";

function makeMemoryStorage(): Storage {
  const data = new Map<string, string>();
  return {
    get length() {
      return data.size;
    },
    clear() {
      data.clear();
    },
    getItem(key: string) {
      return data.has(key) ? data.get(key)! : null;
    },
    key(index: number) {
      return Array.from(data.keys())[index] ?? null;
    },
    removeItem(key: string) {
      data.delete(key);
    },
    setItem(key: string, value: string) {
      data.set(key, value);
    },
  };
}

describe("Wave 7D hotpath optimizations", () => {
  test("chatGallery galleryItems and single-pass viewerImages preserve order and open index", () => {
    const sampleItems: GalleryItem[] = [
      { kind: "image", key: "data:image/png;base64,AAA", src: "data:image/png;base64,AAA", alt: "first" },
      { kind: "tool", key: "data:image/png;base64,BBB", source: "data:image/png;base64,BBB" },
    ];
    expect(galleryItems(sampleItems, "all")).toBe(sampleItems);
    expect(galleryItems(sampleItems, "image")).toHaveLength(1);
    expect(galleryItems(sampleItems, "tool")).toHaveLength(1);

    const rows: AcpmuxRow[] = [
      {
        id: "a1",
        kind: "assistant",
        at: 1,
        text: "![one](data:image/png;base64,AAA)\n![two](data:image/png;base64,BBB)",
      } as AcpmuxRow,
    ];
    const opened = viewerImages(rows, "data:image/png;base64,BBB", "override");
    expect(opened.index).toBe(1);
    expect(opened.images).toHaveLength(2);
    expect(opened.images[0]!.alt).toBe("one");
    expect(opened.images[1]!.alt).toBe("override");

    const fallback = viewerImages(rows, "data:image/png;base64,CCC", "new", "/tmp/c.png");
    expect(fallback).toEqual({
      images: [{ src: "data:image/png;base64,CCC", alt: "new", path: "/tmp/c.png" }],
      index: 0,
    });
  });

  test("motionJudge merges previous/current declarations and enforces once without closures", () => {
    const sample = (y: number): JudgeSample => ({
      label: "card",
      surface: "tracked",
      box: { x: 0, y, width: 100, height: 40 },
      targeted: true,
    });
    const decl: JudgeDeclaration = { key: 1, event: "expand", scope: "targets", once: true };
    const frames: JudgeFrame[] = [];
    // Rest for 3 frames at y=0, then move at frame 4 while decl ended on frame 3, then move again at frame 5
    for (let i = 0; i < 4; i += 1) {
      frames.push({ samples: new Map([["box", sample(0)]]), declared: i === 3 ? [decl] : [] });
    }
    frames.push({ samples: new Map([["box", sample(50)]]), declared: [] });
    const verdict = judgeMotion(frames);
    expect(verdict.undeclared).toBe(0);
    expect(verdict.declared.expand).toBe(1);
  });

  test("managedBy chiefOf, managerDrivingUntil, and takenOver null fast path", () => {
    const sessions = [
      { sessionId: "child", chiefChild: true as const, chiefHome: "home-1" },
      { sessionId: "turn", chiefTurn: { home: "home-1", participant: "chief-alpha" } },
    ];
    expect(chiefOf("child", sessions)).toBe("chief-alpha");
    expect(chiefOf("missing", sessions)).toBeUndefined();

    const driving = managerDrivingUntil(
      { kind: "chief" },
      [],
      [{ name: "Chief", chief: "agent_mux", text: "ping", raw: "ping" }],
    );
    expect(driving).toBe(Infinity);
    expect(managerDrivingUntil({ kind: "chief" }, [])).toBeUndefined();

    const store = makeMemoryStorage();
    expect(isTakenOver("s1", store)).toBe(false);
    takeOverManaged("s1", store);
    expect(isTakenOver("s1", store)).toBe(true);
  });

  test("apps wire fromDetail and list helpers preserve filtering and pagination", async () => {
    const detail = fromDetail({
      app: "demo",
      name: "Demo",
      summary: "Summary",
      publisher: "cmux",
      tier: "verified",
      version: "1.0.0",
      icon: { symbol: "star" },
      categories: ["tools"],
      hide_only: false,
      install: null,
      scopes: [],
      screenshots: ["a.png", "", "b.png"],
      contributes: [
        { kind: "panel", title: "Panel" },
        { kind: "panel", title: "   " },
      ],
      deploy: { targets: ["cloud"], tenancy: ["single"] },
    });
    expect(detail.screenshots).toEqual(["a.png", "b.png"]);
    expect(detail.contributes).toEqual([{ kind: "panel", title: "Panel" }]);
    expect(detail.deploy).toEqual({ targets: ["cloud"], tenancy: ["single"] });

    const seenParams: unknown[] = [];
    const client = {
      async call<T>(op: string, params: Record<string, unknown>): Promise<T> {
        seenParams.push(params);
        if (op === "cmux.apps.catalog.list") {
          return { listings: [], next_cursor: null, revision: 7, examples: true } as T;
        }
        if (op === "cmux.apps.installed.list") {
          return { revision: 3, apps: [] } as T;
        }
        return { revision: 4, updates: [{ app: "demo", version: "2.0.0" }] } as T;
      },
    };
    expect((await listCatalog(client)).revision).toBe(7);
    expect((await listInstalled(client)).revision).toBe(3);
    expect((await listUpdates(client)).updates).toEqual([
      { app: "demo", name: undefined, current_version: undefined, version: "2.0.0", failure: undefined },
    ]);
    expect(seenParams).toHaveLength(3);
  });

  test("accentChoices distinctSwatches drops theme alias only when matching named accent", () => {
    const choices = [
      { value: "theme", label: "Theme", art: false, swatch: "#3b82f6" },
      { value: "blue", label: "Blue", art: false, swatch: "#3b82f6" },
      { value: "red", label: "Red", art: false, swatch: "#ef4444" },
    ];
    expect(distinctSwatches(choices, "blue").map((c) => c.value)).toEqual(["blue", "red"]);
    expect(distinctSwatches(choices, "theme").map((c) => c.value)).toEqual(["theme", "blue", "red"]);
  });

  test("turnShots readTurnShots short-circuits missing before and validates mime", () => {
    expect(readTurnShots({ before: null, after: { mimeType: "image/png", data: "BBB" } })).toBeUndefined();
    expect(
      readTurnShots({
        before: { mimeType: "image/webp", data: "AAA" },
        after: { mimeType: "text/html", data: "BBB" },
      }),
    ).toEqual({
      before: "data:image/webp;base64,AAA",
      after: "data:image/png;base64,BBB",
    });
    expect(shotTurnId([], "missing")).toBeUndefined();
  });

  test("modelStackActions collectMemberIds handles 0, 1, and multi-member dedup", () => {
    expect(collectMemberIds([])).toEqual([]);
    const singleAccount = [{ kind: "harness-account" as const, account: { id: "acc-1" } as never }];
    expect(collectMemberIds(singleAccount)).toEqual(["acc-1"]);
    const singleConnSame = [
      {
        kind: "connection" as const,
        connection: { id: "c-1" } as never,
        harnessAccount: { id: "c-1" } as never,
      },
    ];
    expect(collectMemberIds(singleConnSame)).toEqual(["c-1"]);
    const singleConnDiff = [
      {
        kind: "connection" as const,
        connection: { id: "c-1" } as never,
        harnessAccount: { id: "h-1" } as never,
      },
    ];
    expect(collectMemberIds(singleConnDiff)).toEqual(["c-1", "h-1"]);
    const multi = [
      { kind: "harness-account" as const, account: { id: "a" } as never },
      { kind: "harness-account" as const, account: { id: "b" } as never },
      { kind: "harness-account" as const, account: { id: "a" } as never },
    ];
    expect(collectMemberIds(multi)).toEqual(["a", "b"]);
  });

  test("EnvironmentStore opens default personal environment and notifies multi-listeners", async () => {
    const env: CloudEnvironment = {
      id: "env-1",
      name: "Default",
      scope: "personal",
      is_default: true,
      setup_script: "echo ok",
      env_vars: [],
      secrets: [],
      network: { mode: "full", package_managers: true, domains: [] },
      created_at: "",
      updated_at: "",
      updated_by: "",
    };
    const client: EnvironmentClient = {
      async list() {
        return [{ ...env, id: "env-0", is_default: false }, env];
      },
      async get() {
        return env;
      },
      async update() {
        return env;
      },
      async derive() {
        return { setup: { script: "" } };
      },
    };
    const store = new EnvironmentStore(client);
    let callsA = 0;
    let callsB = 0;
    const unsubA = store.subscribe(() => {
      callsA += 1;
    });
    const unsubB = store.subscribe(() => {
      callsB += 1;
    });
    await store.open();
    expect(store.getSnapshot().original?.id).toBe("env-1");
    expect(callsA).toBeGreaterThanOrEqual(2);
    expect(callsB).toBeGreaterThanOrEqual(2);
    unsubA();
    unsubB();
  });

  test("attentionTabs sorts newest-first and notifies listeners cleanly", () => {
    const parsed = parseAttentionTabs([
      { kind: "tab", tabId: "t1", reason: "first", workspaceTitle: "W", tabTitle: "T1", atMs: 100 },
      { kind: "tab", tabId: "t2", reason: "second", workspaceTitle: "W", tabTitle: "T2", atMs: 250 },
    ]);
    expect(parsed.map((item) => item.tabId)).toEqual(["t2", "t1"]);
    setAttentionTabs(parsed.map((p) => ({ kind: "tab", ...p })));
    expect(attentionTabs()).toHaveLength(2);
    setAttentionTabs([]);
    expect(attentionTabs()).toHaveLength(0);
  });

  test("replayTimeline handles empty and unsorted event records", () => {
    expect(replayTimeline([])).toEqual({ steps: [], duration: 0, tools: [], turnEnds: [] });
    const unsorted: EventRecord[] = [
      { seq: 2, at: 5000, dir: "mux", kind: "turn_result", msg: {} } as EventRecord,
      {
        seq: 1,
        at: 1000,
        dir: "in",
        kind: "update",
        msg: { method: "session/update", params: { update: { sessionUpdate: "tool_call", title: "Run" } } },
      } as EventRecord,
    ];
    const timeline = replayTimeline(unsorted);
    expect(timeline.steps.map((s) => s.seq)).toEqual([1, 2]);
    expect(timeline.duration).toBe(2000);
    expect(timeline.tools).toEqual([{ seq: 1, time: 0, label: "Run" }]);
    expect(timeline.turnEnds).toEqual([{ seq: 2, time: 2000 }]);
  });

  test("turnPreviews replyFromPage handles unsorted chunks and hoisted params", () => {
    const params = turnPreviewParams("sess-1", 10);
    expect(params.kinds).toEqual(["transcript"]);
    const page: EventRecord[] = [
      {
        seq: 12,
        at: 2,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            update: {
              sessionUpdate: "agent_message_chunk",
              messageId: "m1",
              content: { type: "text", text: " world" },
            },
          },
        },
      } as EventRecord,
      {
        seq: 11,
        at: 1,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            update: { sessionUpdate: "agent_message_chunk", messageId: "m1", content: { type: "text", text: "hello" } },
          },
        },
      } as EventRecord,
    ];
    expect(replyFromPage(page, 10)).toBe("hello world");
  });
});
