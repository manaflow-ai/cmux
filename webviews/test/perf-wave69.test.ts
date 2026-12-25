import { describe, expect, test } from "bun:test";
import { mergeQueue, promptImages, recordImages, retireRefusedSteer } from "../src/agent-session/acpmux/direct/queue";
import type { AcpmuxRow, QueuedPrompt } from "../src/agent-session/acpmux/model";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import {
  buildGroupedRows,
  keepUnchanged,
  rowList,
  shortcutCategory,
  visibleBindings,
} from "../src/pages/keybindings/model";
import type { Binding } from "../src/pages/keybindings/types";
import {
  configureThemeSlots,
  defineSlot,
  registerSlotVariant,
  resetSlotsForTest,
  selectedSlotVariant,
} from "../src/slots/registry";
import { looksSecretEnvName, withPasted } from "../src/agent-session/acpmux/cloudOptions/envQuick";
import {
  parseSourceMap,
  resolveReferences,
  sourceMapNodes,
  type MdastNode,
  type MdastRoot,
} from "../src/pages/markdown/sourceMap";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave69: direct/queue", () => {
  test("mergeQueue preserves object identity on unchanged entries and merges duplicate image ids by occurrence", () => {
    const first = mergeQueue(
      [],
      [
        {
          promptId: "p-1",
          prompt: "hello   world\n\tnext",
          images: [
            { id: "img-a", mimeType: "image/png", name: "a.png", width: 100, height: 80 },
            { id: "img-a", mimeType: "image/png", name: "a2.png", width: 100, height: 80 },
          ],
          subagentRetry: { agentId: "ag-1", name: "worker", error: "timeout" },
        },
        { promptId: "bg-done-99", prompt: "ignored background done" },
        { promptId: "p-2", prompt: "second prompt", fromAgent: "reviewer", fromHarness: "codex" },
      ],
    );
    expect(first.length).toBe(2);
    expect(first[0]!.id).toBe("p-1");
    expect(first[1]!.id).toBe("p-2");

    // Seed known bytes + distinct sources on duplicate image ids.
    const { previewOnly: _dropPreview, ...firstFull } = first[0]!;
    const enriched: QueuedPrompt[] = [
      {
        ...firstFull,
        prompt: "hello   world\n\tnext",
        images: [
          { ...first[0]!.images![0]!, src: "data:image/png;base64,AAA", source: { name: "Preview" } },
          { ...first[0]!.images![1]!, src: "data:image/png;base64,AAA", source: { name: "Finder" } },
        ],
      },
      first[1]!,
    ];

    const second = mergeQueue(enriched, [
      {
        promptId: "p-1",
        prompt: "hello world next",
        images: [
          { id: "img-a", mimeType: "image/png", name: "a.png", width: 100, height: 80 },
          { id: "img-a", mimeType: "image/png", name: "a2.png", width: 100, height: 80 },
        ],
        subagentRetry: { agentId: "ag-1", name: "worker", error: "timeout" },
      },
      { promptId: "p-2", prompt: "second prompt", fromAgent: "reviewer", fromHarness: "codex" },
    ]);

    // Unchanged list returns the exact array and entry identities.
    expect(second).toBe(enriched);
    expect(second[0]!.images![0]!.source).toEqual({ name: "Preview" });
    expect(second[0]!.images![1]!.source).toEqual({ name: "Finder" });
  });

  test("promptImages, recordImages, and retireRefusedSteer handle edge cases without unnecessary copies", () => {
    const imgs = promptImages([
      null,
      { id: 123, mimeType: "image/png" },
      {
        id: "i1",
        mimeType: "image/png",
        name: "pic.png",
        width: 64,
        height: 48,
        source: { name: "Preview", bundleId: "com.apple.Preview" },
      },
      { id: "i2", mimeType: "image/jpeg", width: 1.5, height: 48 },
    ]);
    expect(imgs).toEqual([
      {
        id: "i1",
        mimeType: "image/png",
        name: "pic.png",
        width: 64,
        height: 48,
        source: { name: "Preview", bundleId: "com.apple.Preview" },
      },
      { id: "i2", mimeType: "image/jpeg" },
    ]);

    const rec = recordImages({
      images: [{ id: "i1", mimeType: "image/png" }],
      prompt: [
        { type: "text", text: "hi" },
        { type: "image", data: "QUJD" },
      ],
    });
    expect(rec[0]!.src).toBe("data:image/png;base64,QUJD");

    const rows = new Map<string, AcpmuxRow>([
      ["r1", { id: "r1", kind: "user", text: "hi", version: 1, steer: true } as unknown as AcpmuxRow],
    ]);
    const steers = new Map([["s1", "r1"]]);
    const prompts = new Map([["s1", "r1"]]);
    const waiting = [{ rowId: "r2" }];
    const late = ["r3"];
    const [nextWaiting, nextLate] = retireRefusedSteer("s1", rows, steers, prompts, waiting, late);
    expect(nextWaiting).toBe(waiting);
    expect(nextLate).toBe(late);
    expect(rows.get("r1")!.version).toBe(2);
  });
});

describe("perf-wave69: subagents/subsessions", () => {
  test("SubsessionStore reuses SubsessionInfo, run, and place identities across unchanged updates", () => {
    const store = new SubsessionStore();
    let infoTicks = 0;
    let nameTicks = 0;
    const unsubInfo = store.subscribe(() => {
      infoTicks += 1;
    });
    const unsubNames = store.subscribeNames(() => {
      nameTicks += 1;
    });
    try {
      const makeEntry = (overrides: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry => ({
        sessionId: "sub-1",
        name: "worker-1",
        displayName: "Worker 1",
        shortName: "worker-1",
        harness: "codex",
        model: "gpt-5",
        effort: "high",
        cwd: "/repo/a",
        host: "remote-1",
        startedBy: "parent-1",
        status: "running",
        formerNames: [
          "old-1",
          " old-2 ",
          "old-1",
          "old-3",
          "old-4",
          "old-5",
          "old-6",
          "old-7",
          "old-8",
          "old-9",
          "old-2",
        ],
        ...overrides,
      });

      store.set([makeEntry()]);
      const info1 = store.get("sub-1");
      const run1 = store.run("sub-1");
      const place1 = store.place("sub-1");
      expect(info1?.name).toBe("worker-1");
      expect(run1).toEqual({ model: "gpt-5", effort: "high" });
      expect(place1).toEqual({ cwd: "/repo/a", host: "remote-1" });
      expect(infoTicks).toBe(1);
      expect(nameTicks).toBe(1);

      // Fresh object with identical name/info fields must preserve SubsessionInfo, run, and place references.
      store.set([makeEntry()]);
      expect(store.get("sub-1")).toBe(info1);
      expect(store.run("sub-1")).toBe(run1);
      expect(store.place("sub-1")).toBe(place1);
      expect(infoTicks).toBe(1);
      expect(nameTicks).toBe(1);

      // Changing a name field updates name listeners while preserving unchanged run/place identities.
      store.set([makeEntry({ formerNames: ["old-1", "old-new"] })]);
      expect(store.run("sub-1")).toBe(run1);
      expect(store.place("sub-1")).toBe(place1);
      expect(nameTicks).toBe(2);
      expect(infoTicks).toBe(1);

      // Nested waitingOn change must fire an info update.
      store.set([
        makeEntry({
          formerNames: ["old-1", "old-new"],
          status: "waiting",
          waitingOn: { on: "permission" },
        }),
      ]);
      expect(store.get("sub-1")).not.toBe(info1);
      expect(infoTicks).toBe(2);

      // Duplicate-id list exercises setTwice() path cleanly.
      const prevInfo = store.get("sub-1");
      store.set([
        makeEntry({ formerNames: ["old-1", "old-new"], status: "waiting", waitingOn: { on: "permission" } }),
        makeEntry({ formerNames: ["old-1", "old-new"], status: "waiting", waitingOn: { on: "permission" } }),
      ]);
      expect(store.get("sub-1")).toBe(prevInfo);
      expect(infoTicks).toBe(2);
    } finally {
      unsubInfo();
      unsubNames();
    }
  });
});

describe("perf-wave69: pages/keybindings/model", () => {
  test("shortcutCategory matches reference prefix scan across synthetic commands", () => {
    const samples: Parameters<typeof shortcutCategory>[0][] = [
      { command: "showHideAllWindows", source: "default" },
      { command: "custom.actionFromAnyApp", source: "default" },
      { command: "agentChat.send", source: "default" },
      { command: "browser.reload", source: "default" },
      { command: "newTab", source: "default" },
      { command: "palette.toggleTabPin", source: "default" },
      { command: "palette.open", source: "default" },
      { command: "macScreen.open", source: "default" },
      { command: "unknown.action", source: "ghostty" },
      { command: "unknown.action", source: "default" },
      { command: "anything", source: "default", category: "agents" },
      { command: "", source: "default" },
    ];
    expect(samples.map((item) => shortcutCategory(item))).toEqual([
      "System-Wide",
      "System-Wide",
      "Agent Chat & Chief",
      "Browser & Terminal",
      "Tabs & Panes",
      "Tabs & Panes",
      "General & Palette",
      "Tabs & Panes",
      "Browser & Terminal",
      "Other",
      "Agent Chat & Chief",
      "Other",
    ]);
  });

  test("keepUnchanged preserves binding identity with key-order-independent args equality", () => {
    const mk = (
      id: number,
      command: string,
      args: Record<string, unknown> | undefined,
      conflicts: number[] = [],
    ): Binding => ({
      id,
      command,
      title: command,
      key: "cmd+k",
      display: "⌘K",
      when: null,
      source: "default",
      conflicts,
      ...(args !== undefined ? { args } : {}),
    });
    const prev = [
      mk(10, "tab.new", { a: 1, b: [true, { x: "y", z: null }] }, [20]),
      mk(20, "pane.split", undefined, [10]),
    ];
    const nextSame = [
      mk(0, "tab.new", { b: [true, { z: null, x: "y" }], a: 1 }, [1]),
      mk(1, "pane.split", undefined, [0]),
    ];
    const kept = keepUnchanged(prev, nextSame);
    expect(kept[0]).toBe(prev[0]);
    expect(kept[1]).toBe(prev[1]);

    const nextChanged = [
      mk(0, "tab.new", { a: 2, b: [true, { x: "y", z: null }] }, [1]),
      mk(1, "pane.split", { k: "v" }, [0]),
    ];
    const updated = keepUnchanged(prev, nextChanged);
    expect(updated[0]).not.toBe(prev[0]);
    expect(updated[0]!.id).toBe(10);
    expect(updated[0]!.conflicts).toEqual([20]);
    expect(updated[1]).not.toBe(prev[1]);
    expect(updated[1]!.id).toBe(20);

    const vis = visibleBindings([
      ...prev,
      { ...prev[0]!, id: 30, removed: true },
      { ...mk(40, "only.removed", undefined), removed: true },
    ]);
    expect(vis.map((b) => b.id)).toEqual([10, 20, 40]);
    const rl = rowList(vis);
    expect(rl.index.get(rl.ids[2]!)).toBe(2);
    expect(buildGroupedRows(vis).rows.length).toBe(3);
  });
});

describe("perf-wave69: slots/registry", () => {
  test("configureThemeSlots ignores reordered identical maps and selectedSlotVariant short-circuits cleanly", () => {
    resetSlotsForTest();
    try {
      const slot = defineSlot("chat.thinkingIndicator");
      registerSlotVariant(slot, slot.defaultVariant, () => null);
      registerSlotVariant(slot, "alt-look", () => null);
      registerSlotVariant(slot, "override-look", () => null);

      configureThemeSlots({ a: "one", [slot.id]: "alt-look" });
      expect(selectedSlotVariant(slot)).toBe("alt-look");

      // Reordered identical keys must keep the same selection and not spuriously notify.
      configureThemeSlots({ [slot.id]: "alt-look", a: "one" });
      expect(selectedSlotVariant(slot)).toBe("alt-look");

      // Override takes precedence over theme.
      expect(selectedSlotVariant(slot, { overrides: { [slot.id]: "override-look" } })).toBe("override-look");

      // Clearing theme falls back to default.
      configureThemeSlots(undefined);
      expect(selectedSlotVariant(slot)).toBe(slot.defaultVariant);
    } finally {
      resetSlotsForTest();
    }
  });
});

describe("perf-wave69: cloudOptions/envQuick", () => {
  test("withPasted matches O(N*M) reference implementation across 150 randomized cases", () => {
    const refWithPasted = (
      variables: readonly { name: string; value: string }[],
      pasted: readonly { name: string; value: string }[],
    ) => {
      const next = variables.map((variable) => pasted.find((pair) => pair.name === variable.name) ?? variable);
      for (const pair of pasted) if (!variables.some((variable) => variable.name === pair.name)) next.push(pair);
      return next.map(({ name, value }) => ({ name, value }));
    };

    const rand = mulberry32(4901);
    const keys = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L"];
    for (let trial = 0; trial < 150; trial += 1) {
      const n = Math.floor(rand() * 14);
      const m = Math.floor(rand() * 14);
      const vars = Array.from({ length: n }, (_, i) => ({
        name: keys[Math.floor(rand() * keys.length)]!,
        value: `v-${trial}-${i}`,
      }));
      const pasted = Array.from({ length: m }, (_, i) => ({
        name: keys[Math.floor(rand() * keys.length)]!,
        value: `p-${trial}-${i}`,
      }));
      expect(withPasted(vars, pasted)).toEqual(refWithPasted(vars, pasted));
    }
  });

  test("looksSecretEnvName preserves exact classification across secret and non-secret names", () => {
    const secretCases = [
      "OPENAI_API_KEY",
      "DATABASE_URL",
      "REDIS_CACHE_URL",
      "STRIPE_SECRET_KEY",
      "MY_PASSWD_FILE",
      "SESSION_ID",
      "TLS_CERT",
      "SENTRY_DSN",
      "GH_TOKEN",
      "  private_blob  ",
    ];
    const plainCases = [
      "",
      "   ",
      "NODE_ENV",
      "PORT",
      "AUTHOR_NAME",
      "KEYBOARD_LAYOUT",
      "PUBLIC_APP_URL",
      "NEXT_PUBLIC_SITE_URL",
      "LOG_LEVEL",
      "FEATURE_FLAGS",
    ];
    for (const name of secretCases) expect(looksSecretEnvName(name)).toBe(true);
    for (const name of plainCases) expect(looksSecretEnvName(name)).toBe(false);
  });
});

describe("perf-wave69: pages/markdown/sourceMap", () => {
  test("resolveReferences and parseSourceMap share unchanged subtrees and resolve definitions + autolinks", () => {
    const definitions: MdastNode[] = [
      { type: "definition", identifier: "doc", url: "https://example.com/first", title: "First" },
      { type: "definition", identifier: "doc", url: "https://example.com/dup", title: "Dup" },
      { type: "definition", identifier: "img", url: "https://example.com/a.png", title: null },
    ];
    const unchangedChild: MdastNode = { type: "paragraph", children: [{ type: "text", value: "plain" }] };
    const refChild: MdastNode = {
      type: "paragraph",
      children: [
        {
          type: "linkReference",
          identifier: "doc",
          label: "Doc",
          referenceType: "full",
          children: [{ type: "text", value: "Doc" }],
        },
        { type: "imageReference", identifier: "img", label: "Img", referenceType: "full", alt: "pic" },
      ],
    };
    const root: MdastRoot = { type: "root", children: [unchangedChild, refChild] };

    // When no definitions and no source, returns the exact input node.
    expect(resolveReferences(root, [])).toBe(root);

    // Unchanged child keeps its exact object identity; reference nodes resolve to first definition.
    const resolved = resolveReferences(root, definitions);
    expect(resolved.children![0]).toBe(unchangedChild);
    const links = resolved.children![1]!.children!;
    expect(links[0]!.type).toBe("link");
    expect(links[0]!.url).toBe("https://example.com/first");
    expect(links[1]!.type).toBe("image");
    expect(links[1]!.url).toBe("https://example.com/a.png");

    // parseSourceMap + sourceMapNodes end-to-end with stub remark/build.
    const text = "alpha\n\n[doc]: https://example.com/first\n\n[Doc][doc]\n";
    const fakeTree: MdastRoot = {
      type: "root",
      children: [
        {
          type: "paragraph",
          position: { start: { offset: 0 }, end: { offset: 5 } },
          children: [{ type: "text", value: "alpha" }],
        },
        {
          type: "definition",
          identifier: "doc",
          url: "https://example.com/first",
          position: { start: { offset: 7 }, end: { offset: 39 } },
        },
        {
          type: "paragraph",
          position: { start: { offset: 41 }, end: { offset: 51 } },
          children: [
            {
              type: "linkReference",
              identifier: "doc",
              label: "Doc",
              referenceType: "full",
              children: [{ type: "text", value: "Doc" }],
            },
          ],
        },
      ],
    };
    const seenUrls: unknown[] = [];
    const map = parseSourceMap(
      text,
      {
        parse: () => fakeTree,
        runSync: (tree) => tree,
      },
      (builtRoot) => {
        const firstKid = builtRoot.children[0]?.children?.[0];
        if (firstKid?.type === "link") seenUrls.push(firstKid.url);
        return [{ fake: builtRoot.children[0]?.type } as unknown as never];
      },
      (kind, value) => ({ raw: kind, value }) as unknown as never,
    );
    expect(seenUrls).toEqual(["https://example.com/first"]);
    expect(sourceMapNodes(map).length).toBe(3);
  });
});
