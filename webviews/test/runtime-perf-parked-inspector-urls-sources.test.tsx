import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { videoPair } from "../src/agent-session/acpmux/conversation/inlineMedia";
import { pagePathLabel, webSources, withoutLinks } from "../src/agent-session/acpmux/conversation/webSourceList";
import { Inspector } from "../src/agent-session/acpmux/Inspector";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { participant } from "../src/agent-session/acpmux/multiplayer/participants";
import { onboardingPrompt, onboardingPromptText } from "../src/agent-session/acpmux/onboardingPrompt";
import { pageOpensLink } from "../src/agent-session/acpmux/session-info/sessionInfoLinks";
import { gitURLValidation } from "../src/agent-session/acpmux/sourcePickerModel";
import { shortReason } from "../src/agent-session/acpmux/subagents/subagentDoneLineModel";
import type { AcpWireLog, WireEntry } from "../src/agent-session/acpmux/wire";
import { avatarUrl } from "../src/agent-session/guest/redeem";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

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
    getComputedStyle: globalThis.getComputedStyle,
    requestAnimationFrame: globalThis.requestAnimationFrame,
    cancelAnimationFrame: globalThis.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT,
  };
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    Event: dom.window.Event,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return Promise.resolve()
    .then(() => run(dom))
    .finally(() => {
      Object.assign(globalThis, saved);
      dom.window.close();
    });
}

describe("PR #2an runtime perf regressions", () => {
  test("Inspector defers wire-entry rAF updates while parked and catches up on reveal", async () => {
    await withDom(async (dom) => {
      const listeners = new Set<() => void>();
      let entries: WireEntry[] = [];
      const wire = {
        entries: () => entries,
        stats: () => ({ entries: entries.length, dropped: 0, textChars: 0, firstSeq: 1 }),
        subscribe: (fn: () => void) => {
          listeners.add(fn);
          return () => listeners.delete(fn);
        },
      } as unknown as AcpWireLog;

      let scheduled = 0;
      const callbacks: FrameRequestCallback[] = [];
      globalThis.requestAnimationFrame = (cb) => {
        scheduled += 1;
        callbacks.push(cb);
        return scheduled;
      };
      globalThis.cancelAnimationFrame = () => {};

      const container = dom.window.document.getElementById("root")!;
      const root = createRoot(container);
      const snapshot = {
        connection: "connected",
        endpoint: "ws://127.0.0.1:1",
        sessions: [],
        rows: [],
      } as unknown as AcpmuxSnapshot;

      act(() => {
        root.render(<Inspector snapshot={snapshot} sessionEvents={() => []} onClose={() => {}} wire={wire} />);
      });

      const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
      await act(async () => {
        await flushObservers();
      });
      entries = [{ seq: 1, at: 1000, dir: "in", kind: "notification", method: "session/update" }];
      act(() => {
        for (const fn of listeners) fn();
      });
      expect(scheduled).toBe(0);

      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await act(async () => {
        await flushObservers();
      });
      expect(scheduled).toBe(1);
      act(() => {
        while (callbacks.length) callbacks.shift()!(16);
      });

      act(() => {
        root.unmount();
      });
    });
  });

  test("onboardingPrompt finishes immediately without rAF spinning while parked", async () => {
    await withDom((dom) => {
      let rafs = 0;
      globalThis.requestAnimationFrame = () => {
        rafs += 1;
        return rafs;
      };
      globalThis.cancelAnimationFrame = () => {};

      const field = dom.window.document.createElement("div");
      field.className = "nt-field acpmux-md-field";
      Object.defineProperty(field, "offsetWidth", { value: 300, configurable: true });
      Object.defineProperty(field, "offsetHeight", { value: 40, configurable: true });
      field.style.visibility = "visible";
      dom.window.document.body.appendChild(field);
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");

      try {
        expect(onboardingPrompt.start()).toBe(true);
        expect(rafs).toBe(0);
        expect(onboardingPrompt.typedLength()).toBe(onboardingPromptText.length);
      } finally {
        onboardingPrompt.clear();
      }
    });
  });

  test("webSourceList fast paths preserve host stripping, dedupe, decoding, dot-segments, and Punycode", () => {
    const tool = {
      id: "tool-1",
      name: "WebSearch",
      kind: "fetch" as const,
      title: "Search docs",
      status: "completed" as const,
      output:
        'Links: [{"title":"Hooks","url":"https://www.docs.example.com/en/docs/claude-code/hooks.html"},{"title":"Dup","url":"https://www.docs.example.com/en/docs/claude-code/hooks.html"},{"title":"Puny","url":"https://xn--bcher-kva.example/guide"}]\n\n\n\nSummary body',
    };
    const sources = webSources(tool);
    expect(sources).toHaveLength(2);
    expect(sources[0]!.host).toBe("docs.example.com");
    expect(sources[1]!.host).toBe("xn--bcher-kva.example");
    expect(withoutLinks(tool, tool.output)).not.toContain("\n\n\n");

    expect(pagePathLabel("https://docs.example.com/en/docs/claude-code/hooks.html")).toBe("claude-code/hooks");
    expect(pagePathLabel("https://example.com/a/%2e%2e/b.html")).toBe("b");
    expect(pagePathLabel("https://example.com/a/%2e/b.html")).toBe("a/b");
    expect(pagePathLabel("https://example.com/a/%2e./b.html")).toBe("b");
    expect(pagePathLabel("https://docs.example.com/")).toBe("");
    expect(pagePathLabel("https://docs.example.com")).toBe("");
    expect(pagePathLabel("https://docs.example.com/a/my%20page.php")).toBe("a/my page");
    expect(pagePathLabel("https://docs.example.com/a/b/../c/index.html")).toBe("c/index");
    expect(pagePathLabel("https://docs.example.com/a/b/.html")).toBe("b");
    expect(pagePathLabel("not a url")).toBe("");
  });

  test("Punycode-safe URL fast paths in participants, redeem, sessionInfoLinks, inlineMedia, and sourcePickerModel", () => {
    expect(participant("u1", "Ada", "https://avatars.githubusercontent.com/u/1?v=4", true)?.avatar).toBe(
      "https://avatars.githubusercontent.com/u/1?v=4",
    );
    expect(participant("u1", "Ada", "data:image/png;base64,AAAA", false)?.avatar).toBe("data:image/png;base64,AAAA");
    expect(participant("u1", "Ada", "https://xn--invalid---/a.png", true)?.avatar).toBeUndefined();
    expect(avatarUrl("https://cdn.example.com/u/42.png")).toBe("https://cdn.example.com/u/42.png");
    expect(avatarUrl("http://cdn.example.com/u/42.png")).toBeUndefined();
    expect(avatarUrl("https://xn--invalid---/a.png")).toBeUndefined();
    expect(avatarUrl(`https://cdn.example.com/${"a".repeat(1024)}`)).toBeUndefined();

    expect(pageOpensLink("https://github.com/manaflow-ai/cmux/pull/1")).toBe(true);
    expect(pageOpensLink("http://localhost:5173/app")).toBe(true);
    expect(pageOpensLink("https://user:pass@example.com/x")).toBe(false);
    expect(pageOpensLink("cmux://open")).toBe(false);
    expect(pageOpensLink("https://xn--invalid---/x")).toBe(false);

    expect(
      videoPair([
        { src: "https://cdn.example.com/clips/before.mp4?t=1", alt: "before" },
        { src: "https://cdn.example.com/clips/../after.webm", alt: "after" },
      ]),
    ).toHaveLength(2);
    expect(
      videoPair([
        { src: "https://cdn.example.com/clips/before.mp4", alt: "before" },
        { src: "https://cdn.example.com/clips/after.png", alt: "after" },
      ]),
    ).toBeUndefined();

    expect(gitURLValidation("https://gitlab.com/org/repo")).toBeUndefined();
    expect(gitURLValidation("https://gitlab.com/only-one")).toBe("source.url.invalid");
    expect(gitURLValidation("https://user@gitlab.com/org/repo")).toBe("source.url.credentials");
    expect(gitURLValidation("https://gitlab.com/org/repo?x=1")).toBe("source.url.credentials");
    expect(gitURLValidation("http://gitlab.com/org/repo")).toBe("source.url.invalid");

    expect(shortReason("  API error occurred. Retry later.\nstack line 2\nstack line 3")).toBe("API error occurred");
    expect(shortReason("Timed out!\nmore details")).toBe("Timed out!");
  });
});
