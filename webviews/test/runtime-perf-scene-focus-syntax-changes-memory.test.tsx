// l10n-allow-file: unit test fixtures for runtime perf wave #2bf.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AnyRouter } from "@tanstack/react-router";
import { renderToStaticMarkup } from "react-dom/server";
import {
  bubbleLayout,
  bubbleParts,
  imageOriginals,
  stripAttachments,
} from "../src/agent-session/acpmux/conversation/bubbleParts";
import { SettingsContext } from "../src/pages/settings/context";
import { StringMapEditor } from "../src/pages/settings/editors/StringMapEditor";
import type { SchemaRow } from "../src/pages/settings/schema";
import type { SettingsStore } from "../src/pages/settings/store";
import {
  memoryCardState,
  memoryOfferFromRecord,
  settleMemoryOffer,
} from "../src/agent-session/acpmux/conversation/memoryInbox";
import { composerHasDraft } from "../src/agent-session/acpmux/featureTipsModel";
import { withHeader } from "../src/agent-session/acpmux/session-info/changesStatus";
import { SceneStore } from "../src/apps/scene/store";
import { contentFocus } from "../src/pages/shared/pageFocus";
import { syntaxRoleColors, syntaxTokenRules } from "../src/syntax-theme";
import { installFocusModality } from "../src/ui/focusModality";
import { teardownDom } from "./support/domTeardown";

const hex = (digits: string) => `#${digits}`;

function makeDom(html = "<!doctype html><html><body><div id='root'></div></body></html>") {
  const dom = new JSDOM(html, {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    KeyboardEvent: dom.window.KeyboardEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved: Array<[string, boolean, unknown]> = [];
  for (const key of Object.keys(replacements)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = replacements[key];
  }
  return { dom, scope, saved };
}

let activeDom: ReturnType<typeof makeDom> | undefined;

afterEach(async () => {
  if (!activeDom) return;
  const { dom, scope, saved } = activeDom;
  activeDom = undefined;
  await teardownDom(saved, { window: dom.window, scope });
});

describe("SceneStore lazy update and zero-entry props handling", () => {
  test("skips null props on create, skips no-op updates, and deletes on null", () => {
    const store = new SceneStore();
    let notifications = 0;
    store.subscribeNode("n1", () => {
      notifications += 1;
    });
    store.apply([{ op: "create", id: "n1", type: "box", props: { label: "hi", drop: null } }]);
    expect(store.getNode("n1")?.props).toEqual({ label: "hi" });
    expect(notifications).toBe(1);

    // No-op update does not allocate or notify.
    const beforeNode = store.getNode("n1");
    store.apply([{ op: "update", id: "n1", props: { label: "hi", missing: null } }]);
    expect(store.getNode("n1")).toBe(beforeNode);
    expect(notifications).toBe(1);

    // Real update + null delete notifies once.
    store.apply([{ op: "update", id: "n1", props: { label: null, count: 2 } }]);
    expect(store.getNode("n1")?.props).toEqual({ count: 2 });
    expect(notifications).toBe(2);
  });
});

describe("focusModality and pageFocus rAF cancellation", () => {
  test("installFocusModality cancels superseded navigation rAFs and cancels on dispose", () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    let cancelled = 0;
    dom.window.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    dom.window.cancelAnimationFrame = (id) => {
      if (queued.delete(id)) cancelled += 1;
    };
    const dispose = installFocusModality(dom.window.document);
    dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Tab" }));
    expect(queued.size).toBe(1);
    dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "ArrowDown" }));
    expect(queued.size).toBe(1);
    expect(cancelled).toBe(1);
    dispose();
    expect(queued.size).toBe(0);
    expect(cancelled).toBe(2);
  });

  test("contentFocus cancels queued rAF on dispose and ignores stale focus retries", () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    let cancelled = 0;
    dom.window.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    dom.window.cancelAnimationFrame = (id) => {
      if (queued.delete(id)) cancelled += 1;
    };
    let focuses = 0;
    const fc = contentFocus(dom.window as unknown as Window, dom.window.document);
    fc.request();
    fc.mount({
      focus: () => {
        focuses += 1;
      },
    });
    expect(focuses).toBe(1);
    expect(queued.size).toBe(1);
    fc.dispose();
    expect(queued.size).toBe(0);
    expect(cancelled).toBe(1);
    fc.retry();
    expect(focuses).toBe(1);
  });
});

describe("syntax-theme, changesStatus, featureTipsModel, memoryInbox, bubbleParts, StringMapEditor", () => {
  test("syntaxTokenRules and syntaxRoleColors cover every syntax role", () => {
    const fg = hex("eeeeee");
    const bg = hex("111111");
    const colors = syntaxRoleColors({}, "dark", bg, fg);
    expect(colors.variable).toBe(fg);
    expect(colors.keyword.startsWith("#")).toBe(true);
    const rules = syntaxTokenRules({ foreground: fg, background: bg }, (role) => colors[role]);
    expect(rules.length).toBeGreaterThan(15);
    expect(rules[0]?.settings.foreground).toBe(fg);
  });

  test("withHeader merges live header fields, clears stale failing counts, and skips undefined values", () => {
    const merged = withHeader(
      {
        "https://github.com/o/r/pull/1": {
          title: "Old",
          additions: 10,
          deletions: 2,
          checks: "failed",
          failing: 3,
          failingOnBase: 1,
          mergeable: "conflicting",
        },
      },
      {
        "https://github.com/o/r/pull/1": {
          title: "New",
          additions: undefined,
          checks: "passed",
          mergeable: undefined,
        },
      },
    );
    expect(merged["https://github.com/o/r/pull/1"]).toEqual({
      title: "New",
      additions: 10,
      deletions: 2,
      checks: "passed",
    });
  });

  test("composerHasDraft reads ProseMirror and textarea without NodeList spread", () => {
    activeDom = makeDom(
      "<!doctype html><html><body><div class='acpmux-composer-box'><textarea></textarea></div></body></html>",
    );
    const doc = activeDom.dom.window.document;
    expect(composerHasDraft(doc)).toBe(false);
    doc.querySelector("textarea")!.value = "hello";
    expect(composerHasDraft(doc)).toBe(true);
  });

  test("memoryInbox deduplicates up to 3 facts, settles via Set, and counts pending in one pass", () => {
    const offer = memoryOfferFromRecord({
      offerId: "o1",
      file: "CLAUDE.md",
      facts: ["  one ", "one", "", "two", "three", "four"],
      heading: "  Notes ",
      created: true,
    })!;
    expect(offer.facts).toEqual(["one", "two", "three"]);
    expect(offer.heading).toBe("Notes");
    const settled = settleMemoryOffer(offer, { offerId: "o1", accepted: ["one"], dismissed: ["two", "one"] });
    const card = memoryCardState(settled);
    expect(card.pending).toBe(1);
    expect(card.accepted).toBe(1);
    expect(card.settled).toBe(false);
    expect(card.heading).toBeNull();
  });

  test("bubbleParts returns shared empty originals set and partitions strip media in one pass", () => {
    const emptyA = imageOriginals({});
    const emptyB = imageOriginals({ retryAttachments: [] });
    expect(emptyA).toBe(emptyB);
    expect(emptyA.size).toBe(0);

    const row = {
      text: "look",
      inlineParts: [
        { kind: "text", text: "look " },
        { kind: "image", name: "a.png", path: "/tmp/a.png", placed: true },
        { kind: "file", name: "orig.heic", uri: "file:///tmp/orig.heic" },
      ],
      retryAttachments: [{ kind: "image", name: "a.png", path: "/tmp/a.png", originalPath: "/tmp/orig.heic" }],
    } as never;

    const strip = bubbleLayout(row, "strip");
    expect(strip?.parts.length).toBe(1);
    expect(strip?.band.length).toBe(1);
    expect(bubbleParts(row, "strip")?.length).toBe(1);
    expect(stripAttachments(row).length).toBe(1);
  });

  test("StringMapEditor renders sorted own keys and skips __proto__ entries", () => {
    const schemaRow: SchemaRow = {
      key: "agents.env",
      path: ["agents", "env"],
      section: "agents",
      group: { text: "Group", key: null },
      title: { text: "Map", key: null },
      help: null,
      summary: null,
      kind: "string_map",
      default: {},
      default_label: null,
      keywords: [],
      agent_settable: false,
      kept_on_reset_all: false,
      consumers: ["cmux-next"],
      page_hidden: false,
      validation: "",
      accepts: [],
      refuses: [],
    };
    const raw = JSON.parse('{"z.example":"2","a.example":"1","__proto__":"bad"}');
    const html = renderToStaticMarkup(
      <SettingsContext.Provider value={{ store: {} as SettingsStore, router: {} as AnyRouter }}>
        <StringMapEditor row={schemaRow} value={raw} disabled={false} labelId="label" />
      </SettingsContext.Provider>,
    );
    expect(html.indexOf("a.example")).toBeGreaterThan(-1);
    expect(html.indexOf("z.example")).toBeGreaterThan(html.indexOf("a.example"));
    expect(html).not.toContain("__proto__");
  });
});
