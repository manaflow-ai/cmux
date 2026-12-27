import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { isRemoteMedia } from "../src/agent-session/acpmux/chips/replyMediaModel";
import {
  aliasNamedAsRelease,
  isPlan,
  modelFamily,
  shortModelName,
  unrestricted,
} from "../src/agent-session/acpmux/composerPickerModel";
import { baseName } from "../src/agent-session/acpmux/conversation/videoFrames";
import { fillPrompt, suggestedName, wordEnd } from "../src/agent-session/acpmux/savedPrompts";
import { cleanShellOutput } from "../src/agent-session/acpmux/shell/shellRuns";
import { watchToastAvoidance, type StackBox } from "../src/agent-session/acpmux/toastAvoidance";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom(run: (dom: JSDOM) => void | Promise<void>): Promise<void> {
  const dom = new JSDOM("<!doctype html><html><body><div id='dock'></div></body></html>", {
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
  });
  return Promise.resolve()
    .then(() => run(dom))
    .finally(() => {
      Object.assign(globalThis, saved);
      dom.window.close();
    });
}

describe("PR #2ao runtime perf regressions", () => {
  test("watchToastAvoidance defers rAF scheduling while parked and flushes on reveal", async () => {
    await withDom(async (dom) => {
      let rafs = 0;
      const callbacks: FrameRequestCallback[] = [];
      (dom.window as unknown as { requestAnimationFrame: (cb: FrameRequestCallback) => number }).requestAnimationFrame =
        (cb) => {
          rafs += 1;
          callbacks.push(cb);
          return rafs;
        };
      (dom.window as unknown as { cancelAnimationFrame: (id: number) => void }).cancelAnimationFrame = () => {};

      const dock = dom.window.document.getElementById("dock")!;
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");

      const sent: (StackBox | undefined)[] = [];
      const stop = watchToastAvoidance(
        dock,
        (box) => sent.push(box),
        () => ({ left: 10, top: 20, right: 310, bottom: 120 }),
      );
      try {
        expect(rafs).toBe(0);
        expect(sent).toHaveLength(0);

        dom.window.dispatchEvent(new dom.window.Event("resize"));
        expect(rafs).toBe(0);

        dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
        await flushObservers();
        expect(rafs).toBe(1);
        while (callbacks.length) callbacks.shift()!(16);
        expect(sent).toHaveLength(1);
        expect(sent[0]?.right).toBe(310);

        // Queue a new rAF while visible, then park before it fires: the queued rAF must be cancelled
        // and re-scheduled on reveal.
        let cancelled = 0;
        (dom.window as unknown as { cancelAnimationFrame: (id: number) => void }).cancelAnimationFrame = () => {
          cancelled += 1;
        };
        dom.window.dispatchEvent(new dom.window.Event("resize"));
        expect(rafs).toBe(2);
        dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
        await flushObservers();
        expect(cancelled).toBe(1);
        dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
        await flushObservers();
        expect(rafs).toBe(3);
      } finally {
        stop();
      }
    });
  });

  test("cleanShellOutput fast-skip preserves ANSI stripping, CRLF, and progress-bar CR semantics", () => {
    expect(cleanShellOutput("plain output\nline 2")).toBe("plain output\nline 2");
    expect(cleanShellOutput("line 1\r\nline 2\r\n")).toBe("line 1\nline 2\n");
    expect(cleanShellOutput("\u001b[32mgreen\u001b[0m\u001b]0;title\u0007")).toBe("green");
    expect(cleanShellOutput("50%\r100%\nok\rdone")).toBe("100%\ndone");
  });

  test("savedPrompts zero-split firstLine, sticky wordEnd, and folder extraction stay identical", () => {
    expect(suggestedName("/cmd **Fix** `auth` bug\nsecond line")).toBe("Fix auth bug");
    expect(wordEnd("/standup now", 0)).toBe(8);
    expect(wordEnd("/standup now", 4)).toBe(8);
    expect(wordEnd("/standup now", 8)).toBe(8);
    expect(fillPrompt("in {{folder}} on {{branch}} {{custom}}", { cwd: "/Users/me/cmux///", branch: "main" })).toEqual({
      text: "in cmux on main {{custom}}",
      open: [16, 26],
    });
  });

  test("composerPickerModel, videoFrames, and replyMediaModel preserve hoisted/fast-path edge cases", () => {
    expect(isPlan("claude-plan")).toBe(true);
    expect(unrestricted("skip-permissions")).toBe(true);
    expect(shortModelName("Claude Opus 5.5", undefined, "Claude Code")).toBe("Opus 5.5");
    expect(modelFamily("Opus 5.5")).toBe("Opus");
    expect(aliasNamedAsRelease("Opus · 1M context", "Opus 5.5")).toBe("Opus 5.5 · 1M context");
    expect(aliasNamedAsRelease("Opus plan · Sonnet execute", "Opus 5.5")).toBe("Opus plan · Sonnet execute");

    expect(baseName("file:///tmp/my%20clip.mp4///")).toBe("my clip.mp4");
    expect(baseName("C:\\clips\\demo.mov\\")).toBe("demo.mov");

    expect(isRemoteMedia("https://cdn.example.com/clips/demo.mp4?t=1")).toBe(true);
    expect(isRemoteMedia("https://github.com/user-attachments/assets/12345678-abcd")).toBe(true);
    expect(isRemoteMedia("https://github.com/user-attachments/assets/12345678-abcd?raw=1")).toBe(false);
    // WHATWG new URL() yields empty search/hash for trailing ?, #, and ?#.
    expect(isRemoteMedia("https://github.com/user-attachments/assets/12345678-abcd?")).toBe(true);
    expect(isRemoteMedia("https://github.com/user-attachments/assets/12345678-abcd#")).toBe(true);
    expect(isRemoteMedia("https://github.com/user-attachments/assets/12345678-abcd?#")).toBe(true);
    // Percent-encoded dot segments fall back to WHATWG URL normalization.
    expect(isRemoteMedia("https://github.com/user-attachments/assets/%2e%2e/assets/12345678-abcd")).toBe(true);
    expect(isRemoteMedia("https://xn--invalid---/clip.mp4")).toBe(false);
    expect(isRemoteMedia("https://user:pass@cdn.example.com/clip.mp4")).toBe(false);
  });
});
