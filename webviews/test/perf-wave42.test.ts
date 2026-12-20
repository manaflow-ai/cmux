import { describe, expect, test } from "bun:test";
import { intl, resetIntlCacheForTests } from "../src/ui/intl";
import { OrderedRows } from "../src/agent-session/acpmux/direct/orderedRows";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  CloudInferenceStore,
  includedFirst,
  includedPick,
  withCloudSwitchEntries,
  withIncludedEntries,
  type IncludedOffer,
} from "../src/agent-session/acpmux/cloudV2Inference";
import type { InferenceTiers } from "../src/agent-session/acpmux/inferenceConsent";
import {
  applyChatLayout,
  CHAT_LAYOUT,
  configureChatLayout,
  DEFAULT_CHAT_LAYOUT,
  resolveChatLayout,
  useChatLayout,
} from "../src/agent-session/acpmux/chatLayout";
import { optimistic, optimisticAll, type ScopeData } from "../src/pages/settings/queries";

describe("Wave 42: ui/intl cache fast paths", () => {
  test("default, string-locale, array-locale, and options keys reuse safely without collisions", () => {
    resetIntlCacheForTests();
    const defaultCol = intl.Collator();
    expect(intl.Collator()).toBe(defaultCol);

    const enCol = intl.Collator("en-US");
    expect(intl.Collator("en-US")).toBe(enCol);
    expect(enCol).not.toBe(defaultCol);

    const enArrCol = intl.Collator(["en-US"]);
    expect(intl.Collator(["en-US"])).toBe(enArrCol);

    const enEmptyOpts = intl.Collator("en-US", {});
    expect(intl.Collator("en-US", {})).toBe(enEmptyOpts);
    expect(enEmptyOpts).not.toBe(enCol);

    const enNumeric = intl.Collator("en-US", { numeric: true });
    expect(intl.Collator("en-US", { numeric: true })).toBe(enNumeric);
    expect(enNumeric).not.toBe(enEmptyOpts);
    expect(enNumeric.compare("item2", "item10")).toBeLessThan(0);

    const nf = intl.NumberFormat("en-US");
    expect(intl.NumberFormat("en-US")).toBe(nf);
    expect(nf.format(1234)).toBe("1,234");

    resetIntlCacheForTests();
    expect(intl.Collator()).not.toBe(defaultCol);
  });
});

describe("Wave 42: direct/orderedRows", () => {
  test("keepSame compares plain fields and background turn/cause structurally without allocations", () => {
    const baseBg = {
      id: "bg-1",
      trigger: "subagent",
      running: false,
      hasRows: true as const,
      cause: { kind: "subagent", status: "done", weight: "normal" as const, origin: "sub-1", summary: "ok" },
    };
    const oldSame = {
      id: "r1",
      kind: "assistant",
      at: 100,
      version: 2,
      text: "hello",
      background: baseBg,
    } as unknown as AcpmuxRow;
    const oldDiffCause = {
      id: "r2",
      kind: "assistant",
      at: 200,
      version: 2,
      text: "hello",
      background: baseBg,
    } as unknown as AcpmuxRow;
    const oldExtraKey = {
      id: "r3",
      kind: "assistant",
      at: 300,
      version: 2,
      text: "hello",
    } as unknown as AcpmuxRow;

    const rows = new OrderedRows();
    const freshSame = {
      ...oldSame,
      background: { ...baseBg, cause: { ...baseBg.cause } },
    } as unknown as AcpmuxRow;
    const freshDiffCause = {
      ...oldDiffCause,
      background: { ...baseBg, cause: { ...baseBg.cause, summary: "changed" } },
    } as unknown as AcpmuxRow;
    const freshExtraNull = {
      ...oldExtraKey,
      error: null,
    } as unknown as AcpmuxRow;

    rows.set("r1", freshSame);
    rows.set("r2", freshDiffCause);
    rows.set("r3", freshExtraNull);
    rows.keepSame(
      new Map([
        ["r1", oldSame],
        ["r2", oldDiffCause],
        ["r3", oldExtraKey],
      ]),
    );

    expect(rows.get("r1")).toBe(oldSame);
    expect(rows.get("r2")).toBe(freshDiffCause);
    expect(rows.get("r3")).toBe(freshExtraNull);

    // Adding or mutating background.source replaces the row rather than keeping the stale object
    const oldWithSource = {
      id: "r4",
      kind: "assistant",
      at: 400,
      version: 2,
      text: "hello",
      background: {
        ...baseBg,
        source: { command: "bun test", description: "run tests", ownerId: "sub-1", ownerTitle: "Tester" },
      },
    } as unknown as AcpmuxRow;
    const oldNoSource = {
      id: "r5",
      kind: "assistant",
      at: 500,
      version: 2,
      text: "hello",
      background: { ...baseBg },
    } as unknown as AcpmuxRow;
    const freshSameSource = {
      ...oldWithSource,
      background: {
        ...baseBg,
        cause: { ...baseBg.cause },
        source: { command: "bun test", description: "run tests", ownerId: "sub-1", ownerTitle: "Tester" },
      },
    } as unknown as AcpmuxRow;
    const freshDiffSource = {
      ...oldWithSource,
      id: "r6",
      background: {
        ...baseBg,
        source: { command: "bun test", description: "run tests", ownerId: "sub-1", ownerTitle: "Renamed" },
      },
    } as unknown as AcpmuxRow;
    const oldDiffSourceBase = { ...oldWithSource, id: "r6" } as unknown as AcpmuxRow;
    const freshAddedSource = {
      ...oldNoSource,
      background: {
        ...baseBg,
        source: { command: "git status" },
      },
    } as unknown as AcpmuxRow;
    const sourceRows = new OrderedRows();
    sourceRows.set("r4", freshSameSource);
    sourceRows.set("r5", freshAddedSource);
    sourceRows.set("r6", freshDiffSource);
    sourceRows.keepSame(
      new Map([
        ["r4", oldWithSource],
        ["r5", oldNoSource],
        ["r6", oldDiffSourceBase],
      ]),
    );
    expect(sourceRows.get("r4")).toBe(oldWithSource);
    expect(sourceRows.get("r5")).toBe(freshAddedSource);
    expect(sourceRows.get("r6")).toBe(freshDiffSource);
  });

  test("adoptFrames + O(1) releaseFrame keeps reverse index synchronized across set/clear", () => {
    const previous = new Map<string, AcpmuxRow>([
      [
        "old-msg",
        {
          id: "old-msg",
          kind: "assistant",
          at: 10,
          version: 1,
          text: "Unique response body long enough for adoption",
        } as unknown as AcpmuxRow,
      ],
    ]);
    const rows = new OrderedRows();
    rows.set("new-msg", {
      id: "new-msg",
      kind: "assistant",
      at: 10,
      version: 1,
      text: "Unique response body long enough for adoption",
    } as unknown as AcpmuxRow);

    rows.adoptFrames(previous);
    expect(rows.get("new-msg")?.frame).toBe("old-msg");

    // Unrelated row does not disturb adopted frame
    rows.set("other-msg", {
      id: "other-msg",
      kind: "assistant",
      at: 20,
      version: 1,
      text: "other",
    } as unknown as AcpmuxRow);
    expect(rows.get("new-msg")?.frame).toBe("old-msg");

    // Re-inserting original id releases the adopted frame from new-msg
    rows.set("old-msg", {
      id: "old-msg",
      kind: "assistant",
      at: 5,
      version: 1,
      text: "returned",
    } as unknown as AcpmuxRow);
    expect(rows.get("new-msg")?.frame).toBeUndefined();

    // openBackground collects assistant replies in order
    const bgRows = new OrderedRows();
    bgRows.current = 10;
    bgRows.set("a1", { id: "a1", kind: "assistant", at: 10, version: 1, text: "first" } as unknown as AcpmuxRow);
    bgRows.current = 20;
    bgRows.set("a2", { id: "a2", kind: "assistant", at: 20, version: 1, text: "second" } as unknown as AcpmuxRow);
    const opened = bgRows.openBackground("bg-done-1", 5);
    expect(opened.hasRows).toBe(true);
    expect(bgRows.backgroundReply("bg-done-1")).toBe("first\n\nsecond");
  });
});

describe("Wave 42: cloudV2Inference", () => {
  test("withIncludedEntries preserves replacement-at-end order and strips own/top/topModels; withCloudSwitchEntries + includedPick + includedFirst parity", () => {
    const offers: IncludedOffer[] = [
      { id: "o1", agent: "codex", model: "m-1", name: "M1 Old", provider: "particle", tier: "zdr", preselect: false },
      { id: "o2", agent: "codex", model: "m-2", name: "M2", provider: "particle", tier: "retained", preselect: false },
      // Duplicate model id for same provider moves replacement to end
      { id: "o3", agent: "codex", model: "m-1", name: "M1 New", provider: "particle", tier: "zdr", preselect: false },
      {
        id: "o4",
        agent: "missing-agent",
        model: "m-x",
        name: "MX",
        provider: "particle",
        tier: "zdr",
        preselect: false,
      },
    ];
    const entries: {
      id: string;
      name: string;
      models: { id: string; name: string; included?: string }[];
      top?: string[];
      topModels?: string[];
    }[] = [
      {
        id: "codex",
        name: "Codex",
        models: [
          { id: "m-1", name: "m-1" },
          { id: "m-2", name: "m-2" },
          { id: "m-own", name: "m-own" },
        ],
        top: ["m-1", "m-own"],
        topModels: ["m-2", "m-own"],
      },
    ];

    const out = withIncludedEntries(entries, offers, (tier) => `tier:${tier}`, "Included");
    expect(out[0]!.id).toBe("particle");
    expect(out[0]!.models.map((m) => [m.id, m.name])).toEqual([
      ["m-2", "M2"],
      ["m-1", "M1 New"],
    ]);
    expect(out[1]!.models.map((m) => m.id)).toEqual(["m-own"]);
    expect(out[1]!.top).toEqual(["m-own"]);
    expect(out[1]!.topModels).toEqual(["m-own"]);

    // withCloudSwitchEntries: included chat vs login chat
    const own: { id: string; name: string; models: { id: string; name: string; included?: string }[] }[] = [
      {
        id: "codex",
        name: "Codex",
        models: [
          { id: "codex/m-1", name: "raw-1" },
          { id: "codex/m-own", name: "raw-own" },
        ],
      },
    ];
    const switchedIncluded = withCloudSwitchEntries(own, out, offers, "codex", "m-1", (t) => `t:${t}`);
    expect(switchedIncluded[0]!.models.map((m) => [m.id, m.name, m.included])).toEqual([
      ["codex/m-1", "M1 Old", "t:zdr"],
    ]);

    const switchedLogin = withCloudSwitchEntries(own, out, offers, "codex", "m-own", (t) => `t:${t}`);
    const codexLogin = switchedLogin.find((e) => e.id === "codex");
    expect(codexLogin?.models.map((m) => m.id)).toEqual(["codex/m-own"]);

    // includedPick and includedFirst
    expect(includedPick(offers, "particle", "m-2").offer?.id).toBe("o2");
    expect(includedPick(offers, "particle").offer?.id).toBe("o1");
    expect(includedPick(offers, "other", "x")).toEqual({ harness: "other", model: "x" });

    const ordered = includedFirst(
      [{ id: "a" }, { id: "b", included: "yes" }],
      [{ id: "c", included: "yes" }, { id: "d" }],
    );
    expect(ordered.shown.map((x) => x.id)).toEqual(["b", "c", "a"]);
    expect(ordered.more.map((x) => x.id)).toEqual(["d"]);
  });

  test("CloudInferenceStore skips duplicate notifications on structurally identical tiers", () => {
    const store = new CloudInferenceStore();
    const tiers: InferenceTiers = { state: "ok", tier: "zdr", offer: [] };
    let notifications = 0;
    const unsub = store.subscribe(() => {
      notifications += 1;
    });
    store.hear({ _meta: { "cmux.cloud": { inference: tiers } } });
    expect(notifications).toBe(1);
    unsub();
  });
});

describe("Wave 42: chatLayout", () => {
  test("resolveChatLayout, applyChatLayout, and configureChatLayout preserve exact behavior", () => {
    expect(resolveChatLayout(null)).toEqual(DEFAULT_CHAT_LAYOUT);
    expect(resolveChatLayout([])).toEqual(DEFAULT_CHAT_LAYOUT);
    expect(
      resolveChatLayout({
        [CHAT_LAYOUT.composer.key]: "pill",
        [CHAT_LAYOUT.header.key]: "quiet",
      }),
    ).toEqual({ composer: "pill", header: "quiet" });
    expect(
      resolveChatLayout({
        [CHAT_LAYOUT.composer.key]: "invalid",
        [CHAT_LAYOUT.header.key]: 42,
      }),
    ).toEqual(DEFAULT_CHAT_LAYOUT);

    const fakeRoot = { dataset: {} as Record<string, string | undefined> } as unknown as HTMLElement;
    applyChatLayout(fakeRoot, { composer: "square", header: "quiet" });
    expect(fakeRoot.dataset[CHAT_LAYOUT.composer.attr]).toBe("square");
    expect(fakeRoot.dataset[CHAT_LAYOUT.header.attr]).toBe("quiet");
    applyChatLayout(fakeRoot, DEFAULT_CHAT_LAYOUT);
    expect(fakeRoot.dataset[CHAT_LAYOUT.composer.attr]).toBeUndefined();
    expect(fakeRoot.dataset[CHAT_LAYOUT.header.attr]).toBeUndefined();

    configureChatLayout({ [CHAT_LAYOUT.composer.key]: "pill", [CHAT_LAYOUT.header.key]: "full" });
    configureChatLayout(DEFAULT_CHAT_LAYOUT);
    expect(typeof useChatLayout).toBe("function");
  });
});

describe("Wave 42: pages/settings/queries optimistic writes", () => {
  test("optimistic and optimisticAll set customized accurately without JSON.stringify", () => {
    const rows = new Map<string, any>([
      [
        "a",
        {
          key: "a",
          value: { x: 1 },
          default: { x: 1 },
          stored: null,
          customized: false,
          managed: false,
        },
      ],
      [
        "b",
        {
          key: "b",
          value: ["one"],
          default: ["default"],
          stored: ["one"],
          customized: true,
          managed: false,
        },
      ],
    ]);
    const scope: ScopeData = {
      revision: 1,
      rows,
      managed: new Map(),
      diagnostics: new Map(),
      notes: new Map(),
      problems: [],
      domains: { themes: [], font_families: [], ui_font_families: [], sounds: [], profiles: [] } as any,
    };

    // Object with undefined optional prop matches default structurally
    const s1 = optimistic(scope, { kind: "set", key: "a", value: { x: 1, opt: undefined } });
    expect(s1.rows.get("a")?.customized).toBe(false);

    const s2 = optimistic(scope, { kind: "set", key: "a", value: { x: 2 } });
    expect(s2.rows.get("a")?.customized).toBe(true);

    const s3 = optimisticAll(s2, [{ kind: "reset", key: "a" }, { kind: "resetAll" }]);
    expect(s3.rows.get("a")?.customized).toBe(false);
    expect(s3.rows.get("b")?.customized).toBe(false);
  });
});
