import { describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { sampleTimes } from "../src/agent-session/acpmux/changes/treeMotion";
import { landingDeadlineMs } from "../src/agent-session/acpmux/composer/dropOverlayState";
import { splitForMiddleTruncation } from "../src/agent-session/acpmux/composerContextModel";
import { documentName } from "../src/agent-session/acpmux/conversation/artifactPreview";
import { hookRunPreview } from "../src/agent-session/acpmux/conversation/hookRun";
import { useMoreBelowOn } from "../src/agent-session/acpmux/conversation/moreBelow";
import { htmlMarkdown } from "../src/agent-session/acpmux/richClipboard";
import { curlExample, repositoryOf } from "../src/pages/settings/tokens";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom<T>(run: (dom: JSDOM) => Promise<T>): Promise<T> {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.local/" });
  const prevAct = Object.getOwnPropertyDescriptor(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const prevNode = Object.getOwnPropertyDescriptor(globalThis, "Node");
  const prevHTMLElement = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  const prevMutationObserver = Object.getOwnPropertyDescriptor(globalThis, "MutationObserver");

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
    restore("IS_REACT_ACT_ENVIRONMENT", prevAct);
    restore("window", prevWindow);
    restore("document", prevDocument);
    restore("Node", prevNode);
    restore("HTMLElement", prevHTMLElement);
    restore("MutationObserver", prevMutationObserver);
    dom.window.close();
  });
}

describe("Zero-allocation truncation, line-preview, and spread-free helpers", () => {
  const referenceSplit = (value: string): [string, string] => {
    const chars = Array.from(value);
    if (chars.length < 7) return [value, ""];
    const separator = Math.max(...["-", "_", ".", " "].map((mark) => chars.lastIndexOf(mark)));
    const word = chars.length - 1 - separator;
    const tail =
      separator > 0 && word >= 3 && word <= 10 ? word : Math.min(6, Math.max(3, Math.floor(chars.length / 3)));
    return [chars.slice(0, -tail).join(""), chars.slice(-tail).join("")];
  };

  test("splitForMiddleTruncation matches Array.from reference for ASCII and surrogate-pair strings", () => {
    const samples = [
      "short",
      "atlas-web-service",
      "project_alpha_beta",
      "file.config.json",
      "my workspace name",
      "superlongnamewithoutseparators",
      "🚀-launch-service",
      "🔥🎉✨🌟💫🎯🚀",
    ];
    for (const s of samples) {
      expect(splitForMiddleTruncation(s)).toEqual(referenceSplit(s));
    }
  });

  test("hookRunPreview finds first non-blank line without splitting entire output", () => {
    expect(hookRunPreview({ output: { text: "\n  \n  first real line  \nsecond" } } as never)).toBe("first real line");
    expect(hookRunPreview({ output: { text: "   \n\t\n" } } as never)).toBeUndefined();
  });

  test("landingDeadlineMs and sampleTimes compute max durations without spread", () => {
    expect(landingDeadlineMs("none", "100ms")).toBeNull();
    expect(landingDeadlineMs("fade, slide", "120" + "ms, 0.4s")).toBe(650);
    const samples = sampleTimes(
      [
        { path: "a", open: true, start: 100, duration: 50, rows: [] } as never,
        { path: "b", open: true, start: 110, duration: 90, rows: [] } as never,
      ],
      100,
    );
    expect(samples[0]).toBe(100);
    expect(samples[samples.length - 1]).toBe(200);
  });

  test("documentName and tokens helpers preserve regex semantics", () => {
    expect(
      documentName({
        kind: "markdown",
        code: "```\n# not a heading\n```\n## Real   Heading ##",
      } as never),
    ).toBe("Real Heading");
    expect(
      documentName({
        kind: "html",
        code: "<title>A &amp; B &#39;ok&#39;</title>",
      } as never),
    ).toBe("A & B 'ok'");
    expect(repositoryOf("https://github.com/manaflow-ai/cmux.git")).toBe("manaflow-ai/cmux");
    expect(repositoryOf("https://github.com/manaflow-ai/cmux///")).toBe("manaflow-ai/cmux");
    expect(curlExample(["machines"], "https://api.cmux.dev///")).toContain("https://api.cmux.dev/v1/machines");
  });

  test("htmlMarkdown converts headings, quotes, code, lists, and tables with hoisted RegExps", async () => {
    await withDom(async () => {
      const md = htmlMarkdown(
        "<h2>Title  Here</h2><blockquote><p>Quoted</p></blockquote><table><tr><th>A</th><th>B</th></tr><tr><td>x | y</td><td>1</td></tr></table>",
      );
      expect(md).toContain("## Title Here");
      expect(md).toContain("> Quoted");
      expect(md).toContain("| x \\| y | 1 |");
    });
  });
});

describe("useMoreBelowOn parked-tab rAF suppression", () => {
  test("defers scroll rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      let rafCalls = 0;
      let nextId = 1;
      dom.window.requestAnimationFrame = () => {
        rafCalls += 1;
        return nextId++;
      };
      dom.window.cancelAnimationFrame = () => {};

      let boxEl: HTMLDivElement | null = null;
      function Harness() {
        const ref = useRef<HTMLDivElement>(null);
        useMoreBelowOn(ref, "hello");
        return (
          <div
            ref={(el) => {
              ref.current = el;
              boxEl = el;
            }}
          />
        );
      }

      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);
      try {
        await act(async () => {
          root.render(<Harness />);
        });
        expect(rafCalls).toBe(0);

        doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
        await settle();

        boxEl!.dispatchEvent(new dom.window.Event("scroll"));
        expect(rafCalls).toBe(0);

        doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
        await settle();
        expect(rafCalls).toBe(1);
      } finally {
        await act(async () => {
          root.unmount();
        });
        host.remove();
      }
    });
  });
});
