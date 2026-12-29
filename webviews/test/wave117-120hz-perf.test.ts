import { afterEach, describe, expect, test } from "bun:test";
import {
  agentRef,
  resetSessionRefs,
  resolveSessionRef,
  setKnownSessionRefHosts,
  setSessionRefResolver,
  subscribeSessionRefs,
} from "../src/agent-session/acpmux/conversation/sessionRefs";
import { modelChipIconShown, setModelChipIcon } from "../src/agent-session/acpmux/modelChipIcon";
import {
  modelCatalogStateForTests,
  receiveModelCatalog,
  resetModelCatalogForTests,
} from "../src/agent-session/acpmux/modelCatalogHost";
import {
  resetWarmNewTabForTests,
  seedWarmNewTab,
  warmNewTabSessions,
} from "../src/agent-session/acpmux/newtab/warmSnapshot";
import { blockWrapOf, outputWraps, setBlockWrap } from "../src/agent-session/acpmux/conversation/blockWrap";
import {
  draftFrom,
  draftsFrom,
  dropStashed,
  resetStashForTests,
  setStashTab,
  stashDraft,
  stashedNow,
  stashPreview,
  type StashTransport,
} from "../src/agent-session/acpmux/composer/draftStash";
import { sizeStore } from "../src/ui/popupResizeDrag";

afterEach(() => {
  resetSessionRefs();
  setSessionRefResolver(undefined);
  setModelChipIcon(true);
  resetModelCatalogForTests();
  resetWarmNewTabForTests();
  resetStashForTests();
});

describe("Wave 117: 120Hz hot-path optimizations", () => {
  test("sessionRefs agentRef avoids split allocation and COW listeners guard mid-dispatch unsubscribe", async () => {
    expect(agentRef("host-a/my-session")).toEqual({ kind: "name", query: "host-a/my-session" });
    expect(agentRef("10/31")).toBeUndefined();
    expect(agentRef("src/app.ts")).toBeUndefined();
    expect(agentRef("plain-text")).toBeUndefined();

    const hits: string[] = [];
    let unsub2 = () => {};
    const unsub1 = subscribeSessionRefs(() => {
      hits.push("1");
      unsub2();
    });
    unsub2 = subscribeSessionRefs(() => hits.push("2"));

    setKnownSessionRefHosts(["host-a"]);
    expect(hits).toEqual(["1"]);

    setSessionRefResolver(async () => ({ session: { sessionId: "s-1", name: "my-session", host: "host-a" } }));
    const resolved = await resolveSessionRef("host-a/my-session");
    expect(resolved?.sessionId).toBe("s-1");
    expect(hits).toEqual(["1", "1"]);

    unsub1();
  });

  test("modelChipIcon toggles cleanly", () => {
    setModelChipIcon(false);
    expect(modelChipIconShown()).toBe(false);
    setModelChipIcon(true);
    expect(modelChipIconShown()).toBe(true);
  });

  test("modelCatalogHost receiveModelCatalog settles provisional state cleanly", () => {
    receiveModelCatalog({ catalog: null, user: undefined });
    expect(modelCatalogStateForTests().provisional).toBe(false);
  });

  test("warmSnapshot seedWarmNewTab filters malformed entries without Array.filter", () => {
    seedWarmNewTab(
      JSON.stringify({
        sessions: [null, { nope: 1 }, { sessionId: "s-a", title: "Alpha" }, { sessionId: "s-b", title: "Beta" }],
      }),
    );
    expect(warmNewTabSessions().map((s) => s.sessionId)).toEqual(["s-a", "s-b"]);
  });

  test("blockWrap outputWraps detects tables vs prose without per-line trim allocations", () => {
    expect(outputWraps("a long single line of prose output without columns")).toBe(true);
    expect(outputWraps("PID   CMD\n101   node\n102   bun\n")).toBe(false);
    expect(outputWraps("   \n\t\nhello world\n")).toBe(true);

    setBlockWrap("code", true);
    expect(blockWrapOf("code")).toBe(true);
    setBlockWrap("code", false);
    expect(blockWrapOf("code")).toBe(false);
  });

  test("draftStash parses drafts, pushes/drops without filter chains, and handles tab listeners", async () => {
    expect(draftFrom({ id: "d1", text: "hi", at: 1, attachments: [null, { kind: "image" }] })?.attachments.length).toBe(
      1,
    );
    expect(draftsFrom({ drafts: [null, { id: "d1", text: "hello   world", at: 2 }] }).length).toBe(1);
    expect(stashPreview({ id: "d1", text: "  hello\n\tworld  ", at: 1, attachments: [] })).toBe("hello world");

    const store: Record<string, { id: string; text: string; at: number; attachments: unknown[] }[]> = {};
    const transport: StashTransport = {
      async list(chat) {
        return { drafts: store[chat] ?? [] };
      },
      async push(chat, text, attachments) {
        const draft = {
          id: `id-${(store[chat]?.length ?? 0) + 1}`,
          text,
          at: Date.now(),
          attachments: [...attachments],
        };
        store[chat] = [draft, ...(store[chat] ?? [])];
        return { draft };
      },
      async get() {
        return {};
      },
      async drop(chat, id) {
        store[chat] = (store[chat] ?? []).filter((d) => d.id !== id);
        return {};
      },
      async move() {
        return { ids: [] };
      },
    };

    resetStashForTests(transport);
    expect(await stashDraft("c1", "first draft", [])).toBe(true);
    expect(await stashDraft("c1", "second draft", [])).toBe(true);
    expect(stashedNow("c1").length).toBe(2);
    const firstId = stashedNow("c1")[0]!.id;
    expect(await dropStashed("c1", firstId)).toBe(true);
    expect(stashedNow("c1").length).toBe(1);
    setStashTab("tab-1");
  });

  test("popupResizeDrag sizeStore COW listeners skip unsubscribed listeners mid-dispatch", () => {
    const key = "cmux.test.wave117.size";
    globalThis.localStorage?.removeItem(key);
    const store = sizeStore(key, 120);
    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = store.subscribe(() => {
      seen.push("1");
      unsub2();
    });
    unsub2 = store.subscribe(() => seen.push("2"));

    store.set(240);
    expect(store.get()).toBe(240);
    expect(seen).toEqual(["1"]);

    store.set(300);
    expect(store.get()).toBe(300);
    expect(seen).toEqual(["1", "1"]);

    unsub1();
    globalThis.localStorage?.removeItem(key);
  });
});
