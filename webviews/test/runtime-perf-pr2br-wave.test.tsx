// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const saveGlobals = (keys: readonly string[]) => {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
};

type SavedGlobals = ReturnType<typeof saveGlobals>;
let activeTeardown: { dom: JSDOM; saved: SavedGlobals } | null = null;

const setupDom = () => {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const saved = saveGlobals([
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "SVGElement",
    "MutationObserver",
    "Event",
    "MouseEvent",
    "CustomEvent",
    "KeyboardEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.navigator = dom.window.navigator;
  g.Node = dom.window.Node;
  g.Element = dom.window.Element;
  g.HTMLElement = dom.window.HTMLElement;
  g.SVGElement = dom.window.SVGElement;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.MouseEvent = dom.window.MouseEvent;
  g.CustomEvent = dom.window.CustomEvent;
  g.KeyboardEvent = dom.window.KeyboardEvent;
  g.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  activeTeardown = { dom, saved };
  return { dom };
};

const makeVisibility = (doc: Document, initialHidden: boolean) => {
  let hidden = initialHidden;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  return {
    setHidden(next: boolean) {
      hidden = next;
      const EventCtor = doc.defaultView?.Event ?? Event;
      doc.dispatchEvent(new EventCtor("visibilitychange"));
    },
  };
};

afterEach(async () => {
  if (activeTeardown) {
    const { dom, saved } = activeTeardown;
    activeTeardown = null;
    await teardownDom(saved, { window: dom.window });
  }
});

const [
  groupEditorMountMod,
  groupEditorFixturesMod,
  sidebarChatsMountMod,
  sidebarChatsFixturesMod,
  githubLinkMod,
  repoRecoveryMod,
  tailnetMod,
  replyImageMod,
  shortCommandMod,
  artifactPreviewMod,
  deferredParseMod,
  questionCardMod,
  summaryContentMod,
  harnessToolLabelsMod,
  outputsSectionMod,
] = await importWithDom(() =>
  Promise.all([
    import("../src/pages/group-editor/mount"),
    import("../src/pages/group-editor/fixtures"),
    import("../src/pages/sidebar-chats/mount"),
    import("../src/pages/sidebar-chats/fixtures"),
    import("../src/pages/github/githubLink"),
    import("../src/agent-session/acpmux/conversation/repoRecoveryCardModel"),
    import("../src/pages/settings/tailnet"),
    import("../src/agent-session/acpmux/chips/replyImageModel"),
    import("../src/agent-session/acpmux/conversation/shortCommand"),
    import("../src/agent-session/acpmux/conversation/artifactPreview"),
    import("../src/deferred-parse"),
    import("../src/agent-session/acpmux/question/questionCardModel"),
    import("../src/agent-session/acpmux/summary/summaryContent"),
    import("../src/agent-session/acpmux/harnessToolLabels"),
    import("../src/agent-session/acpmux/session-info/outputsSectionModel"),
  ]),
);

describe("PR #2br parked-tab rAF hibernation (group-editor & sidebar-chats)", () => {
  test("mountGroupEditor defers ready rAF while hidden, cancels on re-hide, and fires on reveal", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibility(doc, true);
    const callbacks = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    let cancels = 0;
    const g = globalThis as Record<string, unknown>;
    g.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = ++nextId;
      callbacks.set(id, cb);
      return id;
    };
    g.cancelAnimationFrame = (id: number) => {
      if (callbacks.delete(id)) cancels += 1;
    };

    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      call: async (op: string, params: unknown) => {
        calls.push({ op, params });
        return {};
      },
      subscribe: async () => () => {},
    };
    const host = doc.createElement("div");
    doc.body.append(host);
    let mounted!: ReturnType<typeof groupEditorMountMod.mountGroupEditor>;
    await act(async () => {
      mounted = groupEditorMountMod.mountGroupEditor(host, client as never);
    });
    try {
      await act(async () => {
        mounted.open(groupEditorFixturesMod.fixtureSession({ id: "s1", revision: 1 }));
      });
      expect(callbacks.size).toBe(0);
      expect(calls.length).toBe(0);

      vis.setHidden(false);
      expect(callbacks.size).toBe(1);

      vis.setHidden(true);
      expect(callbacks.size).toBe(0);
      expect(cancels).toBe(1);

      vis.setHidden(false);
      expect(callbacks.size).toBe(1);
      const [[id, cb]] = [...callbacks.entries()];
      callbacks.delete(id!);
      await act(async () => {
        cb!(16);
      });
      expect(calls.some((c) => c.op === "cmux.groupEditor.ready")).toBe(true);
    } finally {
      await act(async () => {
        mounted.unmount();
      });
    }
  });

  test("mountSidebarChats defers ready rAF while hidden and flushes on reveal", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibility(doc, true);
    const callbacks = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    const g = globalThis as Record<string, unknown>;
    g.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = ++nextId;
      callbacks.set(id, cb);
      return id;
    };
    g.cancelAnimationFrame = (id: number) => {
      callbacks.delete(id);
    };

    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      call: async (op: string, params: unknown) => {
        calls.push({ op, params });
        return {};
      },
      subscribe: async () => () => {},
    };
    const host = doc.createElement("div");
    doc.body.append(host);
    let mounted!: ReturnType<typeof sidebarChatsMountMod.mountSidebarChats>;
    await act(async () => {
      mounted = sidebarChatsMountMod.mountSidebarChats(host, client as never, sidebarChatsFixturesMod.FIXTURE_STRINGS);
    });
    try {
      await act(async () => {
        mounted.show(sidebarChatsFixturesMod.fixtureBlock({ part: "earlier", revision: 1 }));
      });
      expect(callbacks.size).toBe(0);
      vis.setHidden(false);
      expect(callbacks.size).toBe(1);
      const [[id, cb]] = [...callbacks.entries()];
      callbacks.delete(id!);
      await act(async () => {
        cb!(16);
      });
      expect(calls.some((c) => c.op === "cmux.sidebarChats.ready")).toBe(true);
    } finally {
      await act(async () => {
        mounted.unmount();
      });
    }
  });
});

describe("PR #2br Punycode-safe zero-URL fast paths", () => {
  test("githubLink.openableLink matches new URL() oracle across clean, port, dot-segment, punycode, and invalid URLs", () => {
    const cases = [
      "https://github.com/manaflow-ai/cmux/pull/123?tab=files#diff-1",
      "https://github.com:8443/org/repo",
      "https://github.com:443/org/repo",
      "https://github.com",
      "https://GITHUB.COM/org/repo",
      "https://github.com/a/../b",
      "https://github.com/a/%2e%2e/b",
      "https://github.com/a/%2E/b",
      "https://github.com/a/%2e.",
      "https://github.com/a?x='quoted'",
      "https://xn--bcher-kva.example/path",
      "https://bücher.example/path",
      "http://github.com/org/repo",
      "javascript:alert(1)",
      "not a url",
      "  https://github.com/trimmed  ",
      "ht\ttps://github.com/with-tab",
    ];
    for (const href of cases) {
      let oracle: string | undefined;
      try {
        const u = new URL(href);
        oracle = u.protocol === "https:" ? u.href : undefined;
      } catch {
        oracle = undefined;
      }
      expect(githubLinkMod.openableLink(href)).toBe(oracle);
    }
  });

  test("repoRecoveryCardModel.githubInstallUrl matches new URL() oracle across edge cases", () => {
    const cases = [
      "https://github.com/apps/cmux/installations/new?state=abc",
      "https://github.com:443/apps/cmux",
      "https://github.com:8443/apps/cmux",
      "https://github.com/a/../b",
      "https://evil-github.com/apps/cmux",
      "http://github.com/apps/cmux",
      "not-a-url",
    ];
    for (const raw of cases) {
      let oracle: string | undefined;
      try {
        const u = new URL(raw);
        oracle = u.protocol === "https:" && u.hostname === "github.com" ? u.toString() : undefined;
      } catch {
        oracle = undefined;
      }
      expect(repoRecoveryMod.githubInstallUrl(raw)).toBe(oracle);
    }
    expect(repoRecoveryMod.githubInstallUrl(null)).toBeUndefined();
  });

  test("tailnetView validates https sign-in URLs cleanly without false accepts or rejects", () => {
    expect(
      tailnetMod.tailnetView({
        state: "needs_login",
        browse_to_url: "https://login.tailscale.com/a/12345?next=%2Fadmin",
      } as never),
    ).toEqual({ kind: "needsLogin", url: "https://login.tailscale.com/a/12345?next=%2Fadmin" });
    expect(
      tailnetMod.tailnetView({
        state: "needs_login",
        browse_to_url: "http://login.tailscale.com/a/12345",
      } as never),
    ).toEqual({ kind: "needsLogin", url: null });
    expect(
      tailnetMod.tailnetView({
        state: "needs_login",
        browse_to_url: "https://login.tailscale.com:99999/badport",
      } as never),
    ).toEqual({ kind: "needsLogin", url: null });
  });
});

describe("PR #2br hot-path allocation & regex cuts", () => {
  test("replyImageModel localImageSource and loadsWithoutClick preserve exact semantics", () => {
    expect(replyImageMod.localImageSource("assets/shot.png?raw=1#top")).toBe("assets/shot.png");
    expect(replyImageMod.localImageSource("assets/shot.png#frag")).toBe("assets/shot.png");
    expect(replyImageMod.localImageSource("assets/shot.png")).toBe("assets/shot.png");
    expect(replyImageMod.localImageSource("https://example.com/a.png")).toBeUndefined();
    expect(replyImageMod.localImageSource("?onlyquery")).toBeUndefined();

    const policy = { remoteImages: "click", clickFreeImageHosts: ["cdn.example.com", "img.test"] } as never;
    expect(replyImageMod.loadsWithoutClick("https://cdn.example.com/a.png", policy)).toBe(true);
    expect(replyImageMod.loadsWithoutClick("https://cdn.example.com.evil/a.png", policy)).toBe(false);
    expect(replyImageMod.loadsWithoutClick("http://cdn.example.com/a.png", policy)).toBe(false);
  });

  test("shortCommand, artifactPreview, deferred-parse, questionCardModel, summaryContent, harnessToolLabels, outputsSectionModel", () => {
    expect(shortCommandMod.trimRawCommand("  git status --short  ", 40)).toBe("git status --short");
    expect(shortCommandMod.trimRawCommand("echo a\r\necho b", 40)).toBe("echo a echo b");

    expect(artifactPreviewMod.artifactKind("xml", '<?xml version="1.0"?><svg></svg>')).toBe("svg");
    expect(artifactPreviewMod.documentName({ kind: "markdown", lang: "md", code: "# Plain Title\nbody" })).toBe(
      "Plain Title",
    );
    expect(artifactPreviewMod.documentName({ kind: "html", lang: "html", code: "<title>Hello World</title>" })).toBe(
      "Hello World",
    );
    expect(
      artifactPreviewMod.artifactFileName({ kind: "html", lang: "html", code: "<p>x</p>", path: "/a/b/c.html" }),
    ).toBe("c.html");

    const deferred = deferredParseMod.deferredFileDiff(
      "diff --git a/gen.js b/gen.js\n+++ b/gen.js\n@@ -1 +1 @@\n-old\n+new\n",
      "k",
      (header) => ({ header }),
      (p) => p === "gen.js",
    );
    expect(deferred?.cmuxDeferredStats).toEqual({ added: 1, deleted: 1 });

    expect(questionCardMod.previewText("\nplain line\n  indented  \n\n")).toBe("plain line\n  indented");
    expect(questionCardMod.previewText("```ts\nconst x = 1;\n```\n")).toBe("const x = 1;");

    expect(
      summaryContentMod.chatHasSummaryContent([
        {
          id: "r1",
          kind: "activity",
          items: [{ tool: { id: "t1", title: "Shell", kind: "execute", command: "gh pr create --fill" } }],
        },
      ] as never),
    ).toBe(true);

    const t = (key: string, params?: Record<string, string>) => (params?.name ? `${key}:${params.name}` : key);
    expect(
      harnessToolLabelsMod.harnessToolLabel(
        t as never,
        { id: "t1", title: "Skill", status: "completed", inputSummary: '{"skill":"/code-review"}' } as never,
        "Skill",
      ),
    ).toBe("tools.skill.done:code-review");
    expect(
      harnessToolLabelsMod.harnessToolLabel(
        t as never,
        { id: "t2", title: "run ScheduleWakeup", status: "in_progress" } as never,
        "run ScheduleWakeup",
      ),
    ).toBe("tools.harness.scheduleWakeup.running");

    const links = outputsSectionMod.outputLinks([
      { id: "a1", kind: "assistant", text: "See https://www.example.com/docs/ for details." },
    ] as never);
    expect(links).toEqual([{ url: "https://www.example.com/docs/", label: "example.com/docs" }]);
  });
});
