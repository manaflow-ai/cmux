import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { isPrivateUrl } from "../src/agent-session/acpmux/chips/linkDisplay";
import { linkHost, repeatsTitle } from "../src/agent-session/acpmux/chips/linkHoverCardModel";
import { setChipHost } from "../src/agent-session/acpmux/chips/host";
import {
  prefetchPullRequest,
  pullRequestAnswer,
  resetPullRequestStore,
} from "../src/agent-session/acpmux/chips/pullRequestStore";
import {
  rememberedCheckpoints,
  trimTurnCheckpointsForHidden,
  useTurnCheckpoints,
} from "../src/agent-session/acpmux/changes/useTurnCheckpoints";
import { watchLiveComposer } from "../src/agent-session/acpmux/chatSnapshot/liveComposer";
import { sourcesLine } from "../src/agent-session/acpmux/conversation/webSourceList";
import { handoffRecord, MAX_CAPSULE_BYTES_V1 } from "../src/agent-session/acpmux/handoff/protocol";
import { reviewedContinuation } from "../src/agent-session/acpmux/handoff/review";
import { cloudFolderName } from "../src/agent-session/acpmux/runLocationDefault";
import { avatarUrl } from "../src/agent-session/guest/redeem";
import { sizeStore } from "../src/ui/popupResizeDrag";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom<T>(run: (dom: JSDOM) => Promise<T>): Promise<T> {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.local/" });
  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const prevNode = Object.getOwnPropertyDescriptor(globalThis, "Node");
  const prevHTMLElement = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  const prevMutationObserver = Object.getOwnPropertyDescriptor(globalThis, "MutationObserver");
  const prevAct = Object.getOwnPropertyDescriptor(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  Object.defineProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT", { configurable: true, value: true });
  Object.defineProperty(globalThis, "window", { configurable: true, value: dom.window });
  Object.defineProperty(globalThis, "document", { configurable: true, value: dom.window.document });
  Object.defineProperty(globalThis, "Node", { configurable: true, value: dom.window.Node });
  Object.defineProperty(globalThis, "HTMLElement", { configurable: true, value: dom.window.HTMLElement });
  Object.defineProperty(globalThis, "MutationObserver", { configurable: true, value: dom.window.MutationObserver });
  const restore = (name: string, prev: PropertyDescriptor | undefined) => {
    if (prev) Object.defineProperty(globalThis, name, prev);
    else delete (globalThis as Record<string, unknown>)[name];
  };
  return run(dom).finally(() => {
    restore("window", prevWindow);
    restore("document", prevDocument);
    restore("Node", prevNode);
    restore("HTMLElement", prevHTMLElement);
    restore("MutationObserver", prevMutationObserver);
    restore("IS_REACT_ACT_ENVIRONMENT", prevAct);
    dom.window.close();
  });
}

afterEach(() => {
  setChipHost(undefined);
  resetPullRequestStore();
  trimTurnCheckpointsForHidden();
});

describe("URL fast paths (isPrivateUrl, linkHost, repeatsTitle)", () => {
  const cases: readonly [string, boolean][] = [
    ["https://github.com/org/repo", false],
    ["https://UPPER.Example.COM/Path?a=1#b", false],
    ["http://sub-1.a-b.co.uk", false],
    ["http://localhost/", true],
    ["http://dev.localhost/app", true],
    ["http://printer.local/", true],
    ["http://api.internal/v1", true],
    ["http://router.lan/", true],
    ["http://intranet/docs", true],
    ["http://127.0.0.1:8080/", true],
    ["http://10.0.0.5/", true],
    ["http://192.168.1.10/", true],
    ["http://8.8.8.8/", false],
    ["http://2130706433/", true],
    ["http://0177.0.0.1/", true],
    ["http://[::1]/", true],
    ["http://[fc00::1]/", true],
    ["http://[2001:4860:4860::8888]/", false],
    ["https://user:pass@example.com:8443/x", false],
    ["https://example.com./", false],
    ["https://example.com\\@localhost/", false],
    ["https://example.com@localhost/", true],
    ["mailto:hi@example.com", false],
    ["not a url", false],
  ];

  test("isPrivateUrl matches URL semantics across domains, IPs, ports, userinfo, and invalid URLs", () => {
    for (const [href, expected] of cases) {
      expect(isPrivateUrl(href)).toBe(expected);
    }
  });

  test("linkHost matches new URL(href).host across all cases", () => {
    for (const [href] of cases) {
      let expected = href;
      try {
        expected = new URL(href).host;
      } catch {
        expected = href;
      }
      expect(linkHost(href)).toBe(expected);
    }
  });

  test("repeatsTitle normalizes scheme, www, trailing slashes, and whitespace", () => {
    expect(repeatsTitle("Example.com", "https://www.example.com///")).toBe(true);
    expect(repeatsTitle("  Foo   Bar  ", "foo bar")).toBe(true);
    expect(repeatsTitle("Example", "https://github.com/org/repo")).toBe(false);
  });
});

describe("sourcesLine distinct-host early-stop", () => {
  test("stops after count distinct hosts and preserves exact more count", () => {
    const sources = [
      { host: "a.com", url: "https://a.com/1", title: "1" },
      { host: "a.com", url: "https://a.com/2", title: "2" },
      { host: "b.com", url: "https://b.com/1", title: "3" },
      { host: "c.com", url: "https://c.com/1", title: "4" },
      { host: "d.com", url: "https://d.com/1", title: "5" },
    ];
    expect(sourcesLine(sources, 0)).toEqual({ named: [], more: 5 });
    expect(sourcesLine(sources, 2)).toEqual({ named: ["a.com", "b.com"], more: 3 });
    expect(sourcesLine(sources, 10)).toEqual({ named: ["a.com", "b.com", "c.com", "d.com"], more: 1 });
  });
});

describe("cloudFolderName ASCII FNV-1a parity", () => {
  const referenceFolderName = (root: string): string => {
    let hash = 0x811c9dc5;
    for (const byte of new TextEncoder().encode(root)) {
      hash ^= byte;
      hash = Math.imul(hash, 0x01000193) >>> 0;
    }
    const name = root.split("/").pop() || "folder";
    return `${name}-${(hash & 0xffffff).toString(16).padStart(6, "0")}`;
  };

  test("matches TextEncoder FNV-1a byte-for-byte on ASCII, edge, and Unicode paths", () => {
    const paths = [
      "/Users/alice/projects/cmux",
      "/Users/alice/projects/cmux/",
      "single",
      "",
      "/",
      "/Users/alice/café/日本語",
      "/tmp/🚀-launch",
    ];
    for (const path of paths) {
      expect(cloudFolderName(path)).toBe(referenceFolderName(path));
    }
  });
});

describe("UTF-8 byte-cap fast paths", () => {
  test("reviewedContinuation enforces exact UTF-8 byte bounds for ASCII and multibyte text", () => {
    expect(() => reviewedContinuation("a".repeat(10), "ref-1", true, "", 10)).not.toThrow();
    expect(() => reviewedContinuation("a".repeat(11), "ref-1", true, "", 10)).toThrow();
    // 3 CJK chars = 9 bytes (fits in 10); 4 CJK chars = 12 bytes (exceeds 10 even though length 4 <= 10)
    expect(() => reviewedContinuation("あいう", "ref-1", true, "", 10)).not.toThrow();
    expect(() => reviewedContinuation("あいうえ", "ref-1", true, "", 10)).toThrow();
  });

  test("handoffRecord validates state set and UTF-8 capsule byte bound", () => {
    const enforcement = { label: "native_policy", isolation: "unverified", policy: "manual", detail: null };
    const coverage = [{ item: "transcript", status: "included", detail: null }];
    const base = {
      handoffId: "h-1",
      handoffKey: "hk-1",
      createdAt: "2026-12-27T00:00:00Z",
      updatedAt: "2026-12-27T00:00:00Z",
      revision: 1,
      state: "draft",
      source: { sessionId: "s-1", cwd: "/repo", harness: "claude", seq: 0, enforcement, coverage },
      target: { sessionId: "s-2", cwd: "/repo", harness: "codex", enforcement, coverage },
      capsule: {
        text: "summary",
        maxBytes: MAX_CAPSULE_BYTES_V1,
        memoryRefs: [],
        checkpoint: null,
        context: { truncated: false, fromSeq: 0, toSeq: 1, bytes: 10, totalBytes: 10 },
      },
      promptId: null,
      turnId: null,
    };
    expect(handoffRecord(base).state).toBe("draft");
    expect(() => handoffRecord({ ...base, state: "bogus" })).toThrow();
    expect(() =>
      handoffRecord({
        ...base,
        capsule: { ...base.capsule, text: "あ".repeat(Math.ceil(MAX_CAPSULE_BYTES_V1 / 3) + 1) },
      }),
    ).toThrow();
  });

  test("avatarUrl enforces 1024-byte UTF-8 cap without rejecting valid https URLs", () => {
    const ok = `https://example.com/${"a".repeat(500)}`;
    expect(avatarUrl(ok)).toBe(ok);
    expect(avatarUrl(`https://example.com/${"a".repeat(1020)}`)).toBeUndefined();
    // 340 * 3 = 1020 bytes + 20 ASCII bytes = 1040 bytes > 1024, though UTF-16 length is 360 <= 1024
    expect(avatarUrl(`https://example.com/${"あ".repeat(340)}`)).toBeUndefined();
  });
});

describe("LRU hit-promotion in pullRequestStore and useTurnCheckpoints", () => {
  test("pullRequestStore refresh promotes updated entry so active PR survives eviction at MAX_KEPT", async () => {
    let fetchedAt = 1;
    setChipHost(async () => ({ fetchedAt: fetchedAt++, reading: false }));
    const urlOf = (n: number) => `https://github.com/org/repo/pull/${n}`;

    for (let i = 1; i <= 200; i += 1) {
      prefetchPullRequest(urlOf(i));
    }
    await settle();

    // Refresh #1 with a newer answer so it promotes to MRU; #2 is now the oldest.
    prefetchPullRequest(urlOf(1));
    await settle();

    prefetchPullRequest(urlOf(201));
    await settle();

    expect(pullRequestAnswer(urlOf(1))).toBeDefined();
    expect(pullRequestAnswer(urlOf(2))).toBeUndefined();
    expect(pullRequestAnswer(urlOf(201))).toBeDefined();
  });

  test("rememberedCheckpoints promotes accessed session so hot chat survives 16-session cap", async () => {
    await withDom(async (dom) => {
      const read = async () => null;
      let latestRequest: ((rowId: string) => void) | undefined;
      function Harness({ sessionId }: { sessionId: string }) {
        const { request } = useTurnCheckpoints(read, sessionId);
        latestRequest = request;
        return null;
      }
      const host = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(host);
      const root = createRoot(host);
      try {
        for (let i = 1; i <= 16; i += 1) {
          await act(async () => {
            root.render(<Harness sessionId={`chat-${i}`} />);
          });
          await act(async () => {
            latestRequest!("row-1");
            await settle();
          });
        }

        // Touch chat-1 so it moves to MRU; chat-2 becomes the LRU entry.
        expect(rememberedCheckpoints("chat-1").size).toBe(1);

        await act(async () => {
          root.render(<Harness sessionId="chat-17" />);
        });
        await act(async () => {
          latestRequest!("row-1");
          await settle();
        });

        expect(rememberedCheckpoints("chat-1").size).toBe(1);
        expect(rememberedCheckpoints("chat-2").size).toBe(0);
        expect(rememberedCheckpoints("chat-17").size).toBe(1);
      } finally {
        await act(async () => {
          root.unmount();
        });
        host.remove();
      }
    });
  });
});

describe("Storage write-skip and parked-tab liveComposer rAF suppression", () => {
  test("sizeStore skips removeItem for absent retired keys and removes present ones", () => {
    const backing = new Map<string, string>([["old.present", "300"]]);
    const removed: string[] = [];
    const orig = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      value: {
        getItem: (k: string) => backing.get(k) ?? null,
        setItem: (k: string, v: string) => backing.set(k, v),
        removeItem: (k: string) => {
          removed.push(k);
          backing.delete(k);
        },
      },
    });
    try {
      sizeStore("popup.width", 200, ["old.absent", "old.present"]);
      expect(removed).toEqual(["old.present"]);
      expect(backing.has("old.present")).toBe(false);
    } finally {
      if (orig) Object.defineProperty(globalThis, "localStorage", orig);
      else delete (globalThis as Record<string, unknown>).localStorage;
    }
  });

  test("watchLiveComposer suppresses rAF while parked and schedules catch-up when visible", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      const root = doc.createElement("div");
      root.id = "root";
      doc.body.appendChild(root);

      const view = doc.defaultView!;
      let rafCalls = 0;
      let nextId = 1;
      Object.defineProperty(view, "CSS", {
        configurable: true,
        value: { supports: () => true },
      });
      view.requestAnimationFrame = () => {
        rafCalls += 1;
        return nextId++;
      };
      view.cancelAnimationFrame = () => {};

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const stop = watchLiveComposer(doc);
      expect(rafCalls).toBe(0);

      // Mutate DOM while hidden: MutationObserver callback must not schedule rAF.
      root.appendChild(doc.createElement("span"));
      await settle();
      expect(rafCalls).toBe(0);

      // Unhide page: visibility listener schedules a catch-up rAF.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);

      stop();
      root.remove();
    });
  });
});

describe("invalid Punycode URL fallback parity", () => {
  test("delegates xn-- labels to WHATWG URL parser", () => {
    expect(isPrivateUrl("https://xn---.localhost/")).toBe(false);
    expect(isPrivateUrl("https://xn--a.localhost/")).toBe(false);
    expect(linkHost("https://xn---.com/")).toBe("https://xn---.com/");
    expect(linkHost("https://xn--99999999.com/")).toBe("https://xn--99999999.com/");
  });
});
