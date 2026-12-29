import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { isGitHubRepo } from "../src/agent-session/acpmux/conversation/githubConnect";
import { answerOf, answerPreview, nextStepAsk } from "../src/agent-session/acpmux/conversation/nextStepAsk";
import { profileName } from "../src/agent-session/acpmux/customizeBar/customizeBarModel";
import { isCloudPick } from "../src/agent-session/acpmux/newtab/startedProject";
import {
  parseCompareMode,
  parseDesign,
  parseFocus,
  parseNewsLayout,
  parseSheetLayout,
  parseSheetLinks,
  parseSpan,
} from "../src/pages/changelog/store";
import { pointerAnchor, usePointerMenuPosition } from "../src/ui/pointerMenuPosition";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom(run: (dom: JSDOM) => void | Promise<void>): Promise<void> {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
  });
  const saved = {
    window: globalThis.window,
    document: globalThis.document,
    HTMLElement: globalThis.HTMLElement,
    Node: globalThis.Node,
    Event: globalThis.Event,
    MutationObserver: globalThis.MutationObserver,
    ResizeObserver: globalThis.ResizeObserver,
    IS_REACT_ACT_ENVIRONMENT: (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT,
  };
  class StubResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  }
  Object.assign(dom.window, { ResizeObserver: StubResizeObserver });
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    Event: dom.window.Event,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: StubResizeObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return Promise.resolve()
    .then(() => run(dom))
    .finally(() => {
      Object.assign(globalThis, saved);
      dom.window.close();
    });
}

describe("PR #2aq runtime perf regressions", () => {
  test("usePointerMenuPosition defers rAF while parked, cancels queued rAF on hide, and catches up on reveal", async () => {
    await withDom(async (dom) => {
      let rafs = 0;
      let cancelled = 0;
      const callbacks: FrameRequestCallback[] = [];
      (dom.window as unknown as { requestAnimationFrame: (cb: FrameRequestCallback) => number }).requestAnimationFrame =
        (cb) => {
          rafs += 1;
          callbacks.push(cb);
          return rafs;
        };
      (dom.window as unknown as { cancelAnimationFrame: (id: number) => void }).cancelAnimationFrame = () => {
        cancelled += 1;
      };

      const popup = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(popup);
      const source = pointerAnchor(40, 80, 120);

      function Harness() {
        const place = usePointerMenuPosition(popup, source);
        return <div data-side={place?.side ?? ""} />;
      }

      const root = createRoot(dom.window.document.getElementById("root")!);
      act(() => {
        root.render(<Harness />);
      });

      // Trigger resize while visible -> queues rAF; hiding cancels it and sets pending.
      dom.window.dispatchEvent(new dom.window.Event("resize"));
      expect(rafs).toBe(1);
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
      await act(async () => {
        await flushObservers();
      });
      expect(cancelled).toBe(1);

      // Additional resizes while parked schedule zero rAFs.
      dom.window.dispatchEvent(new dom.window.Event("resize"));
      expect(rafs).toBe(1);

      // Reveal re-schedules catch-up rAF once.
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await act(async () => {
        await flushObservers();
      });
      expect(rafs).toBe(2);
      act(() => {
        while (callbacks.length) callbacks.shift()!(16);
      });

      act(() => {
        root.unmount();
      });
    });
  });

  test("changelog cached hashParams preserves all route parsers across hash formats", () => {
    const hash =
      "#/?from=1.2.0&to=1.3.0&area=chat&entry=Speed&n=7&design=ledger&news=stack&sheet=grid&compare=toggle&prs=row";
    expect(parseSpan(hash)).toEqual({ from: "1.2.0", to: "1.3.0" });
    expect(parseFocus(hash)).toEqual({ area: "chat", entry: "Speed", n: "7" });
    expect(parseDesign(hash)).toBe("ledger");
    expect(parseNewsLayout(hash)).toBe("stack");
    expect(parseSheetLayout(hash)).toBe("grid");
    expect(parseCompareMode(hash)).toBe("toggle");
    expect(parseSheetLinks(hash)).toBe("row");

    expect(parseSpan("#?to=2.0.0")).toEqual({ to: "2.0.0" });
    expect(parseDesign("")).toBe("sheet");
    expect(parseFocus("#/?")).toBeUndefined();
  });

  test("nextStepAsk, githubConnect, startedProject, and customizeBarModel preserve hoisted RegExp semantics", () => {
    const ask = nextStepAsk("Intro\n\n[taste] Which option (`a?`)?\n- **Ship now**\n- `Wait`\n");
    expect(ask?.tag).toBe("taste");
    expect(ask?.options.map((o) => o.label)).toEqual(["Ship now", "Wait"]);
    expect(answerOf("Which option?", "> Claude: Which option?\n\nShip now")).toBe("Ship now");
    expect(answerPreview("> Claude: Which option?\n\nShip now")).toEqual({
      answer: "Ship now",
      question: "Claude: Which option?",
    });

    expect(isGitHubRepo("manaflow-ai/cmux")).toBe(true);
    expect(isGitHubRepo("manaflow-ai/..")).toBe(false);
    expect(isCloudPick("github:manaflow-ai/cmux")).toBe(true);
    expect(profileName("  My Profile!! 2026 ")).toBe("my-profile-2026");
    expect(profileName("---___")).toBeUndefined();
  });
});
