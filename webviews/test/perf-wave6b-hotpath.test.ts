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
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 6B hot-path parity", () => {
  test("paneNoticeStore, extensionChipModel, envVars, and teamAuditModel preserve exact optional keys", async () => {
    const env = setupDom();
    try {
      const [{ readPaneNotices }, { extensionChipsFrom, withChipText }, { withFolder }, { teamAuditParams }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/paneNoticeStore"),
            import("../src/agent-session/acpmux/composer/extensionChipModel"),
            import("../src/agent-session/acpmux/cloudOptions/envVars"),
            import("../src/agent-session/acpmux/teamAudit/teamAuditModel"),
          ]),
        );

      const notices = readPaneNotices([
        { id: "n1", title: "Hello" },
        { id: "n2", title: "Act", detail: "More", button: "Go", enabled: false },
      ]);
      expect(notices).toEqual([
        { id: "n1", title: "Hello" },
        { id: "n2", title: "Act", detail: "More", button: "Go", enabled: false },
      ]);
      expect("detail" in notices[0]!).toBe(false);
      expect("button" in notices[0]!).toBe(false);

      const chips = extensionChipsFrom({
        chips: [
          { app: "a", extension: "e", id: "c1", label: "L1", insert: "@one" },
          { app: "a", extension: "e", id: "c2", label: "L2", detail: "D", insert: "@two" },
        ],
      });
      expect("detail" in chips[0]!).toBe(false);
      expect(chips[1]!.detail).toBe("D");
      expect(withChipText("hello world", 5, "@one")).toEqual({ text: "hello @one world", caret: 10 });

      const plainVars = withFolder([], { name: "FOO", file: ".env", secret: false }, true);
      expect(plainVars).toHaveLength(1);
      expect("secret" in plainVars[0]!).toBe(false);

      const secretVars = withFolder([], { name: "API_KEY", file: ".env", secret: true, hosts: ["api.x"] }, true);
      expect(secretVars[0]!.secret).toBe(true);

      const noWhere = teamAuditParams("7d", "person", 1_700_000_000_000);
      expect("where" in noWhere).toBe(false);
      const withWhere = teamAuditParams("7d", "person", 1_700_000_000_000, "csv", { model: "sonnet" });
      expect(withWhere.where).toEqual({ model: "sonnet" });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("queuedRowsState, chatHeaderToolsModel, and githubIdentities preserve DOM & collection parity", async () => {
    const env = setupDom();
    try {
      const [{ queuedRowsState }, { guardedChatMenu }, { githubIdentities }] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/queuedRowsState"),
          import("../src/agent-session/acpmux/header/chatHeaderToolsModel"),
          import("../src/pages/settings/components/githubIdentities"),
        ]),
      );

      const host = env.dom.window.document.createElement("div");
      host.innerHTML =
        '<div class="acpmux-queued" data-prompt-id="p1"><div class="acpmux-queued-clamp"><span>Steer</span>Hello world</div>' +
        '<div class="acpmux-queued-image-slot" data-image-id="img1" data-thumbnail="loaded"><img class="acpmux-queued-image" title="shot.png" /></div></div>';
      env.dom.window.document.body.appendChild(host);
      expect(queuedRowsState()).toEqual([
        {
          promptId: "p1",
          text: "Hello world",
          editing: false,
          images: [{ id: "img1", label: "shot.png", thumbnail: "loaded" }],
        },
      ]);

      let ran = 0;
      let active = true;
      const menu = guardedChatMenu(
        [
          "separator",
          {
            key: "m1",
            label: "Run",
            icon: "play",
            onSelect: () => {
              ran += 1;
            },
          },
        ],
        () => active,
      );
      expect(menu[0]).toBe("separator");
      const entry = menu[1];
      if (entry && entry !== "separator") {
        entry.onSelect?.();
        active = false;
        entry.onSelect?.();
      }
      expect(ran).toBe(1);

      const rows = githubIdentities(undefined, [
        {
          id: "cli-1",
          name: "octocat",
          default: true,
          signedIn: true,
          detail: "",
        } as never,
      ]);
      expect(rows).toHaveLength(1);
      expect(rows[0]!.login).toBe("octocat");
      expect(rows[0]!.default).toBe(true);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
