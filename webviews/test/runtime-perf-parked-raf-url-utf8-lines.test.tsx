import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { remoteImageHost } from "../src/agent-session/acpmux/chips/replyImageModel";
import { watchOutputViewport } from "../src/agent-session/acpmux/conversation/outputViewport";
import { previewAddress } from "../src/agent-session/acpmux/conversation/previewChipModel";
import { watchSideways } from "../src/agent-session/acpmux/conversation/sideways";
import { installStackEdge } from "../src/agent-session/acpmux/conversation/stackEdge";
import { seedDevRecents } from "../src/agent-session/acpmux/devRecents";
import { promptBytes } from "../src/agent-session/guest/guestPrompts";
import { remoteImageURL } from "../src/pages/markdown/host";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { appendSetupOutput, lastOutputLine, SETUP_OUTPUT_CAP } from "../src/worktreeRecipe";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom<T>(run: (dom: JSDOM) => Promise<T>): Promise<T> {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.local/" });
  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const prevNode = Object.getOwnPropertyDescriptor(globalThis, "Node");
  const prevHTMLElement = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  const prevMutationObserver = Object.getOwnPropertyDescriptor(globalThis, "MutationObserver");
  const prevRaf = Object.getOwnPropertyDescriptor(globalThis, "requestAnimationFrame");
  const prevCaf = Object.getOwnPropertyDescriptor(globalThis, "cancelAnimationFrame");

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
    restore("requestAnimationFrame", prevRaf);
    restore("cancelAnimationFrame", prevCaf);
    dom.window.close();
  });
}

describe("worktreeRecipe zero-alloc backward line scan and UTF-8 cap", () => {
  const refLastLine = (output: string): string => {
    const all = output.split(/\r?\n/);
    for (let i = all.length - 1; i >= 0; i -= 1) {
      const line = all[i]!.trim();
      if (line) return line;
    }
    return "";
  };

  test("lastOutputLine matches split(/\\r?\\n/) reverse-scan across edge cases", () => {
    const samples = [
      "",
      "   \t  ",
      "\n\r\n   \n",
      "single line",
      "  padded line  ",
      "line 1\nline 2\n",
      "line 1\r\nline 2\r\n\r\n",
      "first\n   \r\n\t\n",
      `${"noise\n".repeat(500)}  final status ok  \r\n\n`,
    ];
    for (const sample of samples) {
      expect(lastOutputLine(sample)).toBe(refLastLine(sample));
    }
  });

  test("appendSetupOutput truncates cleanly on UTF-8 character boundary", () => {
    const chunk = "あ".repeat(Math.ceil(SETUP_OUTPUT_CAP / 3) + 50);
    const out = appendSetupOutput("", "0", {
      output: chunk,
      outputStart: "0",
      outputEnd: "1",
      running: false,
    } as never);
    const encoded = new TextEncoder().encode(out);
    expect(encoded.byteLength).toBeLessThanOrEqual(SETUP_OUTPUT_CAP);
    expect(out.includes("\uFFFD")).toBe(false);
  });
});

describe("UTF-8 promptBytes and URL fast paths", () => {
  test("promptBytes matches TextEncoder byte length for ASCII and Unicode", () => {
    const samples = ["", "hello world", "a".repeat(2048), "café", "日本語テスト", "launch 🚀🔥"];
    const enc = new TextEncoder();
    for (const s of samples) {
      expect(promptBytes(s)).toBe(enc.encode(s).byteLength);
    }
  });

  test("remoteImageHost matches new URL() for https domains, ports, userinfo, and invalid URLs", () => {
    const cases = [
      "https://cdn.example.com/pic.png",
      "https://CDN.Example.COM/img?w=200#top",
      "https://example.com:8443/pic.png",
      "https://user:pass@example.com/pic.png",
      "http://example.com/pic.png",
      "https://[::1]/pic.png",
      "https://127.0.0.1/pic.png",
      "data:image/png;base64,AAAA",
      "not a url",
    ];
    for (const src of cases) {
      let expected: string | undefined;
      try {
        const url = new URL(src);
        expected = url.protocol === "https:" && !url.username && !url.password ? url.host : undefined;
      } catch {
        expected = undefined;
      }
      expect(remoteImageHost(src)).toBe(expected);
    }
  });

  test("previewAddress matches new URL() across localhost, domains, default ports, paths, and dot segments", () => {
    const cases = [
      "http://localhost:5173/",
      "http://localhost:5173",
      "http://localhost:3000/admin",
      "http://localhost:3000/admin/",
      "http://localhost:80/app",
      "https://example.com:443/dashboard/",
      "https://example.com:80/dashboard",
      "https://app.example.com/v1/items?a=1#frag",
      "http://localhost:5173/a/../b/",
      "http://localhost:5173/index.html",
      "http://127.0.0.1:8080/api/",
      "http://[::1]:3000/",
      "not a url",
    ];
    for (const url of cases) {
      let expected = url;
      try {
        const parsed = new URL(url);
        const path = parsed.pathname === "/" ? "" : parsed.pathname.replace(/\/$/, "");
        expected = `${parsed.host}${path}`;
      } catch {
        expected = url;
      }
      expect(previewAddress(url)).toBe(expected);
    }
  });

  test("remoteImageURL encodes normalized URL as base64url and rejects invalid URLs", () => {
    expect(remoteImageURL("not-a-url", "/img/")).toBe("");
    const out = remoteImageURL("https://example.com/a b.png", "/img/");
    expect(out.startsWith("/img/")).toBe(true);
    expect(out.includes("=")).toBe(false);
    expect(out.includes("+")).toBe(false);
    expect(out.includes("/a b")).toBe(false);
  });
});

describe("Storage write-skip (devRecents)", () => {
  test("seedDevRecents skips localStorage.setItem when already seeded identically", () => {
    const backing = new Map<string, string>();
    let sets = 0;
    const orig = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      value: {
        getItem: (k: string) => backing.get(k) ?? null,
        setItem: (k: string, v: string) => {
          sets += 1;
          backing.set(k, v);
        },
        removeItem: (k: string) => backing.delete(k),
      },
    });
    try {
      seedDevRecents();
      expect(sets).toBe(1);
      seedDevRecents();
      expect(sets).toBe(1);
    } finally {
      if (orig) Object.defineProperty(globalThis, "localStorage", orig);
      else delete (globalThis as Record<string, unknown>).localStorage;
    }
  });
});

describe("Parked-tab rAF suppression and visibility catch-up", () => {
  test("watchOutputViewport defers rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      const node = doc.createElement("div");
      doc.body.appendChild(node);

      let rafCalls = 0;
      let nextId = 1;
      const queued = new Map<number, FrameRequestCallback>();
      dom.window.requestAnimationFrame = (cb) => {
        rafCalls += 1;
        const id = nextId++;
        queued.set(id, cb);
        return id;
      };
      dom.window.cancelAnimationFrame = (id) => {
        queued.delete(id);
      };

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const stop = watchOutputViewport(node, () => {});
      expect(rafCalls).toBe(0);

      node.appendChild(doc.createElement("span"));
      await settle();
      expect(rafCalls).toBe(0);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);

      stop();
      node.remove();
    });
  });

  test("installStackEdge defers rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      const stack = doc.createElement("div");
      doc.body.appendChild(stack);

      let rafCalls = 0;
      let nextId = 1;
      const raf = () => {
        rafCalls += 1;
        return nextId++;
      };
      const caf = () => {};
      Object.defineProperty(globalThis, "requestAnimationFrame", { configurable: true, value: raf });
      Object.defineProperty(globalThis, "cancelAnimationFrame", { configurable: true, value: caf });

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const stop = installStackEdge(stack);
      expect(rafCalls).toBe(0);

      stack.appendChild(doc.createElement("section"));
      await settle();
      expect(rafCalls).toBe(0);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);

      stop();
      stack.remove();
    });
  });

  test("watchSideways defers rAF flush while parked and flushes pending dirty boxes on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      const container = doc.createElement("div");
      container.setAttribute("data-code", "");
      doc.body.appendChild(container);

      let rafCalls = 0;
      let nextId = 1;
      dom.window.requestAnimationFrame = () => {
        rafCalls += 1;
        return nextId++;
      };
      dom.window.cancelAnimationFrame = () => {};

      const stop = watchSideways(container);
      expect(rafCalls).toBe(0);

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await settle();
      container.dispatchEvent(new dom.window.Event("scroll"));
      expect(rafCalls).toBe(0);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);

      stop();
      container.remove();
    });
  });
});

describe("invalid Punycode URL fallback parity", () => {
  test("delegates xn-- labels to WHATWG URL parser in remoteImageHost and previewAddress", () => {
    expect(remoteImageHost("https://xn---.com/a.png")).toBeUndefined();
    expect(remoteImageHost("https://xn--99999999.com/a.png")).toBeUndefined();
    expect(remoteImageHost("https://XN---.COM/a.png")).toBeUndefined();
    expect(previewAddress("http://xn---.com/app")).toBe("http://xn---.com/app");
    expect(previewAddress("http://xn--99999999.com:5173/app")).toBe("http://xn--99999999.com:5173/app");
  });
});
