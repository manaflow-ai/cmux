// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "MutationObserver",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv() {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  Object.assign(globalThis, {
    window: win,
    document: dom.window.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
  });
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 21Z", () => {
  test(
    "frontmatter, shareState, cardState, and McpServersCard preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const frontmatter = await importWithDom(() => import("../src/pages/markdown/frontmatter"));
        const share = await importWithDom(() => import("../src/agent-session/acpmux/share/shareState"));
        const card = await importWithDom(() => import("../src/agent-session/acpmux/question/cardState"));
        const mcpCard = await importWithDom(() => import("../src/pages/settings/components/McpServersCard"));

        expect(frontmatter.frontmatterRows('title: "Demo"\ntags: [alpha, "beta"]\nnote: |\n  line1\n  line2')).toEqual([
          { key: "title", value: "Demo" },
          { key: "tags", value: ["alpha", "beta"] },
          { key: "note", value: "line1 line2" },
        ]);

        const view = share.shareView([]);
        expect(view.requests).toEqual([]);
        expect(share.inviteStep(view, "@alice", "view")).toEqual({ kind: "invite" });

        const question = {
          id: "q1",
          state: { kind: "pending" as const },
          items: [
            {
              id: "i1",
              prompt: "First?",
              options: [{ id: "o1", label: "Yes" }],
              multiSelect: false,
              allowsOther: false,
            },
            {
              id: "i2",
              prompt: "Second?",
              options: [{ id: "o2", label: "No" }],
              multiSelect: false,
              allowsOther: false,
            },
          ],
        };
        const initial = card.cardState(question as never);
        const step = card.sendCard(initial, { type: "number", value: 1 });
        expect(step.state.activeItem).toBe(1);
        expect(step.effect).toEqual({ type: "none" });
        const step2 = card.sendCard(step.state, { type: "number", value: 1 });
        expect(step2.effect.type).toBe("submit");
        expect(card.sendCard(initial, { type: "escape" }).effect).toEqual({ type: "resign" });

        expect(mcpCard.serverTitle("my_notes")).toBe("My notes");
        expect(mcpCard.serverTitle("linear")).toBe("Linear");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
