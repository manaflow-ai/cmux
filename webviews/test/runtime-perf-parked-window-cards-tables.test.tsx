import { describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { attachTreeMotion } from "../src/agent-session/acpmux/changes/treeMotionDom";
import {
  ARTIFACT_FRAME_URL,
  SHARED_ARTIFACT_FRAME_URL,
} from "../src/agent-session/acpmux/conversation/artifactSandbox";
import { isLongPrompt } from "../src/agent-session/acpmux/conversation/chiefPromptBubbleModel";
import { useLineWindow } from "../src/agent-session/acpmux/conversation/lineWindow";
import { answerOf, answerPreview, chosenAnswer } from "../src/agent-session/acpmux/conversation/nextStepAsk";
import { canRender, renderFrameURL } from "../src/agent-session/acpmux/conversation/renderCardModel";
import { tableHtml, tableMarkdown, tableTsv } from "../src/agent-session/acpmux/conversation/tableFormats";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom<T>(run: (dom: JSDOM) => Promise<T>, url = "https://cmux.local/"): Promise<T> {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url });
  const prevAct = Object.getOwnPropertyDescriptor(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const prevNode = Object.getOwnPropertyDescriptor(globalThis, "Node");
  const prevHTMLElement = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  const prevMutationObserver = Object.getOwnPropertyDescriptor(globalThis, "MutationObserver");
  const prevRaf = Object.getOwnPropertyDescriptor(globalThis, "requestAnimationFrame");
  const prevCaf = Object.getOwnPropertyDescriptor(globalThis, "cancelAnimationFrame");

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
    restore("requestAnimationFrame", prevRaf);
    restore("cancelAnimationFrame", prevCaf);
    dom.window.close();
  });
}

describe("Zero-allocation line threshold and table/ask helpers", () => {
  test("isLongPrompt matches exact 6-line and 600-char boundaries", () => {
    expect(isLongPrompt("a".repeat(600))).toBe(false);
    expect(isLongPrompt("a".repeat(601))).toBe(true);
    expect(isLongPrompt("1\n2\n3\n4\n5\n6")).toBe(false);
    expect(isLongPrompt("1\n2\n3\n4\n5\n6\n7")).toBe(true);
    expect(isLongPrompt("\n".repeat(6))).toBe(true);
  });

  test("tableFormats handles pipes, HTML escapes, multiline cells, and large tables", () => {
    const table = {
      align: ["left", "right"] as ("left" | "right")[],
      header: ["Name", "Value"],
      rows: [
        ["a | b", '1 < 2 & "3"'],
        ["multi\nline  cell", "ok"],
      ],
    };
    expect(tableMarkdown(table)).toContain('| a \\| b | 1 < 2 & "3" |');
    expect(tableTsv(table)).toContain("multi line cell\tok");
    expect(tableHtml(table)).toContain("1 &lt; 2 &amp; &quot;3&quot;");
    expect(tableHtml(table)).toContain("multi<br>line cell");

    const bigRows = Array.from({ length: 5_000 }, (_, i) => [String(i), "x", "y"]);
    const bigTsv = tableTsv({ align: [], header: ["a"], rows: bigRows });
    expect(bigTsv.startsWith("a\t\t\n0\tx\ty")).toBe(true);
  });

  test("nextStepAsk hoisted quote prefix and first-line slice preserve exact behavior", () => {
    const ask = { question: "Ship now?", options: [{ label: "Yes" }, { label: "No" }], tag: "next", rest: "" };
    expect(chosenAnswer(ask, "  Ship it today  \nwith follow-up tests")).toBe("Ship it today");
    expect(answerOf("Ship now?", "> Claude: Ship now?\n\nYes please")).toBe("Yes please");
    expect(answerPreview("> Claude: Ship now?\n\nYes please")).toEqual({
      question: "Claude: Ship now?",
      answer: "Yes please",
    });
  });
});

describe("renderFrameURL location-keyed caching", () => {
  test("caches endpoint per location.href and updates when location.href changes", () => {
    const prev = Object.getOwnPropertyDescriptor(globalThis, "location");
    const setHref = (href: string) => {
      Object.defineProperty(globalThis, "location", { configurable: true, value: { href } });
    };
    try {
      setHref("cmux-agent://pane/chat/1");
      expect(renderFrameURL()).toBe(ARTIFACT_FRAME_URL);
      expect(canRender()).toBe(true);
      expect(renderFrameURL()).toBe(ARTIFACT_FRAME_URL);

      setHref("cmux-page://cmux.agent/chat/2");
      expect(renderFrameURL()).toBe(SHARED_ARTIFACT_FRAME_URL);

      setHref("https://example.com/");
      expect(renderFrameURL()).toBeUndefined();
      expect(canRender()).toBe(false);
    } finally {
      if (prev) Object.defineProperty(globalThis, "location", prev);
      else delete (globalThis as Record<string, unknown>).location;
    }
  });
});

describe("Parked-tab rAF suppression (treeMotionDom and lineWindow)", () => {
  test("attachTreeMotion defers snapshot rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      const container = doc.createElement("div");
      doc.body.appendChild(container);

      let rafCalls = 0;
      let nextId = 1;
      Object.defineProperty(globalThis, "requestAnimationFrame", {
        configurable: true,
        value: () => {
          rafCalls += 1;
          return nextId++;
        },
      });
      Object.defineProperty(globalThis, "cancelAnimationFrame", { configurable: true, value: () => {} });

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const stop = attachTreeMotion(container, "b");
      expect(rafCalls).toBe(0);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await settle();
      expect(rafCalls).toBe(1);

      stop();
      container.remove();
    });
  });

  test("useLineWindow defers scroll rAF while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      let rafCalls = 0;
      let nextId = 1;
      dom.window.requestAnimationFrame = () => {
        rafCalls += 1;
        return nextId++;
      };
      dom.window.cancelAnimationFrame = () => {};

      let scrollerEl: HTMLPreElement | null = null;
      function Harness() {
        const box = useRef<HTMLPreElement>(null);
        const win = useLineWindow(box, 500, true, "Output", 500);
        return (
          <pre
            ref={(el) => {
              box.current = el;
              scrollerEl = el;
            }}
          >
            <span ref={win?.top} />
            <span ref={win?.bottom} />
          </pre>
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

        scrollerEl!.dispatchEvent(new dom.window.Event("scroll"));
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
