import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  MAX_MOUNTED_OUTPUT_LINES,
  splitOutputLines,
} from "../src/agent-session/acpmux/backgroundTasks/backgroundTaskOutputModel";
import { followActionsWidth } from "../src/agent-session/acpmux/composerScrollLane";
import { githubRepository } from "../src/agent-session/acpmux/githubRepository";
import { htmlText } from "../src/agent-session/acpmux/pasteText";
import { appHref, linkHref, safeHref } from "../src/agent-session/acpmux/replyHref";
import { installAdaptiveSelection } from "../src/ui/adaptiveSelection";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom<T>(run: (dom: JSDOM) => Promise<T>): Promise<T> {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.local/" });
  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const prevNode = Object.getOwnPropertyDescriptor(globalThis, "Node");
  const prevHTMLElement = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  const prevMutationObserver = Object.getOwnPropertyDescriptor(globalThis, "MutationObserver");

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
    dom.window.close();
  });
}

describe("splitOutputLines single-pass tail windowing parity", () => {
  const referenceSplit = (output: string) => {
    if (!output) return { startLine: 1, lines: [], omittedLines: 0 };
    const normalized = output.replace(/\r\n/g, "\n").replace(/\n$/, "");
    if (normalized.length === 0) return { startLine: 1, lines: [], omittedLines: 0 };
    const all = normalized.split("\n");
    if (all.length <= MAX_MOUNTED_OUTPUT_LINES) return { startLine: 1, lines: all, omittedLines: 0 };
    const omittedLines = all.length - MAX_MOUNTED_OUTPUT_LINES;
    return { startLine: omittedLines + 1, lines: all.slice(omittedLines), omittedLines };
  };

  test("matches reference implementation across empty, CRLF, trailing CR, and overflow logs", () => {
    const samples = [
      "",
      "\n",
      "\r\n",
      "\n\n",
      "\r\n\r\n",
      "single",
      "a\nb\n",
      "a\r\nb\r\n",
      "a\r\n\r",
      "a\r\r\n",
      Array.from({ length: MAX_MOUNTED_OUTPUT_LINES + 250 }, (_, i) => `line-${i + 1}`).join("\r\n") + "\r\n",
      Array.from({ length: MAX_MOUNTED_OUTPUT_LINES + 5 }, (_, i) => `row-${i}`).join("\n"),
    ];
    for (const sample of samples) {
      expect(splitOutputLines(sample)).toEqual(referenceSplit(sample));
    }
  });
});

describe("replyHref fast paths and Punycode / dot-segment safety", () => {
  const referenceSafeHref = (href: string): string | undefined => {
    if (!/^https?:/i.test(href.trim())) return undefined;
    try {
      const url = new URL(href);
      if (url.protocol !== "http:" && url.protocol !== "https:") return undefined;
      if (url.username || url.password || !url.hostname) return undefined;
      return url.href;
    } catch {
      return undefined;
    }
  };

  test("safeHref matches new URL() across canonical, Punycode, dot-segment, credentials, and invalid URLs", () => {
    const cases = [
      "https://github.com/manaflow-ai/cmux/blob/main/index.ts",
      "https://example.com/",
      "https://example.com/docs/guide.html?tab=1&q=a+b#sec-2",
      "https://example.com/a/./b/../c",
      "https://example.com/.hidden",
      "https://UPPER.Example.COM/Path",
      "https://example.com",
      "https://example.com:8443/api",
      "https://user:pass@example.com/phish",
      "https://xn--bcher-kva.example/foo",
      "https://xn--invalid-punycode---.com/bar",
      "http://127.0.0.1:3000/test",
      "https://[::1]/test",
      "javascript:alert(1)",
      "../relative/path",
      "  https://example.com/trimmed  ",
      "not a url",
    ];
    for (const href of cases) {
      expect(safeHref(href)).toBe(referenceSafeHref(href));
    }
  });

  test("appHref and linkHref accept cmux app links and short-circuit non-cmux URLs", () => {
    expect(appHref("cmux://workspace/ws_123")).toBe("cmux://workspace/ws_123");
    expect(appHref("cmux-dev://settings/connections/github")).toBe("cmux-dev://settings/connections/github");
    expect(appHref("https://example.com/foo")).toBeUndefined();
    expect(linkHref("https://example.com/foo")).toBe("https://example.com/foo");
    expect(linkHref("cmux://settings")).toBe("cmux://settings");
  });
});

describe("githubRepository fast path and edge cases", () => {
  test("normalizes https, www, ssh, scp, bare, and .github remotes identically", () => {
    expect(githubRepository("https://github.com/manaflow-ai/cmux")).toBe("manaflow-ai/cmux");
    expect(githubRepository("https://www.github.com/manaflow-ai/cmux.git")).toBe("manaflow-ai/cmux");
    expect(githubRepository("https://github.com/acme/.github")).toBe("acme/.github");
    expect(githubRepository("git@github.com:manaflow-ai/cmux.git")).toBe("manaflow-ai/cmux");
    expect(githubRepository("ssh://git@github.com:22/manaflow-ai/cmux.git")).toBe("manaflow-ai/cmux");
    expect(githubRepository("github.com/manaflow-ai/cmux")).toBe("manaflow-ai/cmux");
    expect(githubRepository("https://gitlab.com/manaflow-ai/cmux")).toBeUndefined();
    expect(githubRepository("https://github.com/a/../b/c")).toBe("b/c");
    expect(githubRepository("https://github.com/org/repo/extra")).toBeUndefined();
  });
});

describe("pasteText hoisted RegExps", () => {
  test("normalizes CRLF, block breaks, pre, and pre-line whitespace", async () => {
    await withDom(async () => {
      expect(htmlText("<p>hello   world</p><p>next\r\nline</p>")).toBe("hello world\nnext line");
      expect(htmlText("<pre>  a\r\n  b  </pre>")).toBe("  a\n  b");
      expect(htmlText('<div style="white-space: pre-wrap">a   b\r\nc  d</div>')).toBe("a   b\nc  d");
      expect(htmlText("<p>one<br>two   three</p>")).toBe("one\ntwo three");
    });
  });
});

describe("Parked-tab rAF suppression and catch-up (composerScrollLane & adaptiveSelection)", () => {
  test("followActionsWidth defers mutation rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      const box = doc.createElement("div");
      box.className = "acpmux-composer-box";
      const field = doc.createElement("div");
      const chrome = doc.createElement("div");
      chrome.className = "acpmux-chrome-area";
      box.appendChild(field);
      box.appendChild(chrome);
      doc.body.appendChild(box);

      let rafCalls = 0;
      let nextId = 1;
      dom.window.requestAnimationFrame = () => {
        rafCalls += 1;
        return nextId++;
      };
      dom.window.cancelAnimationFrame = () => {};

      const stop = followActionsWidth(field)!;
      expect(rafCalls).toBe(0);

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await settle();

      // Mutate sibling chrome while parked: must not schedule rAF.
      chrome.appendChild(doc.createElement("button"));
      await settle();
      expect(rafCalls).toBe(0);

      // Reveal page: catches up with one rAF.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);

      stop();
      box.remove();
    });
  });

  test("installAdaptiveSelection defers selection/theme rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      let rafCalls = 0;
      let nextId = 1;
      dom.window.requestAnimationFrame = () => {
        rafCalls += 1;
        return nextId++;
      };
      dom.window.cancelAnimationFrame = () => {};

      installAdaptiveSelection(doc);
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await settle();

      doc.dispatchEvent(new dom.window.Event("selectionchange"));
      dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
      expect(rafCalls).toBe(0);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);
    });
  });
});
