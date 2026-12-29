import { afterAll, beforeEach, describe, expect, test } from "bun:test";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import path from "node:path";
import babel from "@babel/core";
import reactCompiler from "babel-plugin-react-compiler";
import { JSDOM } from "jsdom";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { TEXT_ROLL_WIDTH } from "../src/ui/motion/TextRoll";

const WEBVIEW_ROOT = path.resolve(import.meta.dir, "..");
const TARGET_FILES = [
  "src/agent-session/acpmux/subagents/trayGlide.ts",
  "src/agent-session/acpmux/subagents/trayMotionModel.ts",
];
const TARGET_SET = new Set(TARGET_FILES.map((rel) => path.join(WEBVIEW_ROOT, rel)));

const compiledSources = new Map<string, string>();
const compileStats = new Map<string, { ok: number; slots: number; errors: string[] }>();

for (const rel of TARGET_FILES) {
  const abs = path.join(WEBVIEW_ROOT, rel);
  const src = readFileSync(abs, "utf8");
  const errors: string[] = [];
  let ok = 0;
  let slots = 0;
  const result = babel.transformSync(src, {
    filename: abs,
    parserOpts: { plugins: ["typescript"] },
    plugins: [
      [
        reactCompiler,
        {
          target: REACT_COMPILER_TARGET,
          logger: {
            logEvent(_fn: unknown, ev: { kind: string; memoSlots?: number; detail?: { reason?: string } }) {
              if (ev.kind === "CompileError") errors.push(ev.detail?.reason ?? "CompileError");
              if (ev.kind === "CompileSuccess") {
                ok += 1;
                slots += ev.memoSlots ?? 0;
              }
            },
          },
        },
      ],
    ],
    babelrc: false,
    configFile: false,
  });
  compileStats.set(rel, { ok, slots, errors });
  compiledSources.set(abs, result?.code ?? src);
}

plugin({
  name: "wave17-react-compiler-loader",
  setup(build) {
    build.onLoad({ filter: /subagents\/(?:trayGlide|trayMotionModel)\.ts(?:\?.*)?$/ }, (args) => {
      const cleanPath = args.path.split("?")[0]!;
      const compiled = compiledSources.get(cleanPath);
      if (!compiled) return undefined;
      return { contents: compiled, loader: "ts" };
    });
  },
});

const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
});
const prevWindow = globalThis.window;
const prevDocument = globalThis.document;
const prevNode = globalThis.Node;
const prevElement = globalThis.Element;
const prevHTMLElement = globalThis.HTMLElement;
const prevResizeObserver = globalThis.ResizeObserver;
const prevActEnv = (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT;

Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  IS_REACT_ACT_ENVIRONMENT: true,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
});

afterAll(() => {
  Object.assign(globalThis, {
    window: prevWindow,
    document: prevDocument,
    Node: prevNode,
    Element: prevElement,
    HTMLElement: prevHTMLElement,
    ResizeObserver: prevResizeObserver,
    IS_REACT_ACT_ENVIRONMENT: prevActEnv,
  });
});

const React = await import("react");
const { act, createElement, useRef } = React;
const { createRoot } = await import("react-dom/client");
const { useGlide } = (await import(
  "../src/agent-session/acpmux/subagents/trayGlide.ts?wave17" as string
)) as typeof import("../src/agent-session/acpmux/subagents/trayGlide");
const { TRAY_ENTER_ATTR, TRAY_GHOST, useTrayMotion } = (await import(
  "../src/agent-session/acpmux/subagents/trayMotionModel.ts?wave17" as string
)) as typeof import("../src/agent-session/acpmux/subagents/trayMotionModel");

describe("wave17 compiled subagent tray motion hooks", () => {
  beforeEach(() => {
    dom.window.document.getElementById("root")!.innerHTML = "";
  });

  test("both trayGlide.ts and trayMotionModel.ts compile cleanly under React Compiler", () => {
    for (const rel of TARGET_FILES) {
      const stats = compileStats.get(rel)!;
      expect(stats.errors).toEqual([]);
      expect(stats.ok).toBeGreaterThan(0);
      const abs = path.join(WEBVIEW_ROOT, rel);
      expect(TARGET_SET.has(abs)).toBe(true);
      expect(compiledSources.get(abs)).toContain("react/compiler-runtime");
    }
  });

  test("compiled useGlide animates moved parts from last laid-out place without render-time layout reads", () => {
    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    const animations: Array<{ keyframes: Keyframe[]; id: string }> = [];
    let partLeft = 10;
    let rowWidth = 200;
    let glideChildFn: (() => void) | undefined;

    function Row({ tick }: { tick: number }) {
      const rowRef = useRef<HTMLDivElement | null>(null);
      glideChildFn = useGlide(rowRef, ".part");
      return createElement(
        "div",
        { ref: rowRef, "data-tick": tick },
        createElement("span", { className: "part" }, String(tick)),
      );
    }

    const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
    const origGetAnimations = dom.window.Element.prototype.getAnimations;
    const origAnimate = dom.window.Element.prototype.animate;
    dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      const left = this.classList.contains("part") ? partLeft : 0;
      const width = this.classList.contains("part") ? 20 : rowWidth;
      return { left, top: 0, right: left + width, bottom: 20, width, height: 20, x: left, y: 0, toJSON() {} };
    };
    dom.window.Element.prototype.getAnimations = function () {
      return [];
    };
    dom.window.Element.prototype.animate = function (keyframes: Keyframe[] | PropertyIndexedKeyframes | null) {
      const rec = { keyframes: Array.isArray(keyframes) ? keyframes : [], id: "", cancel() {} };
      animations.push(rec);
      return rec as unknown as Animation;
    };

    try {
      act(() => root.render(createElement(Row, { tick: 0 })));
      expect(animations.length).toBe(0);

      // Re-render shifts part from left=10 to left=30 while row width stays 200.
      partLeft = 30;
      act(() => root.render(createElement(Row, { tick: 1 })));
      expect(animations.length).toBe(1);
      expect(animations[0]!.keyframes[0]).toEqual({ translate: "-20px 0" });
      expect(animations[0]!.id).toBe("acpmux-glide");

      // Child-only move glides via glideChild without re-rendering Row.
      partLeft = 50;
      glideChildFn?.();
      expect(animations.length).toBe(2);
      expect(animations[1]!.keyframes[0]).toEqual({ translate: "-20px 0" });

      // Row re-render during an ongoing TextRoll width ease (SLIDE) does not start a competing glide.
      dom.window.Element.prototype.getAnimations = function (options?: GetAnimationsOptions) {
        return options?.subtree ? ([{ id: TEXT_ROLL_WIDTH }] as unknown as Animation[]) : [];
      };
      partLeft = 65;
      act(() => root.render(createElement(Row, { tick: 2 })));
      expect(animations.length).toBe(2);
      dom.window.Element.prototype.getAnimations = function () {
        return [];
      };

      // Row width resize suppresses glide.
      rowWidth = 260;
      partLeft = 70;
      act(() => root.render(createElement(Row, { tick: 3 })));
      expect(animations.length).toBe(2);

      act(() => root.unmount());
    } finally {
      dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
      dom.window.Element.prototype.getAnimations = origGetAnimations;
      dom.window.Element.prototype.animate = origAnimate;
    }
  });

  test("compiled useTrayMotion keeps ref callback stable while honoring updated exits flag on unmount", () => {
    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    const shown = { current: "chat-1" as string | undefined };
    const seenRefs: Array<unknown> = [];

    const origAnimate = dom.window.Element.prototype.animate;
    dom.window.Element.prototype.animate = function () {
      return { cancel() {} } as unknown as Animation;
    };

    function Card({ enters, exits, open }: { enters: boolean; exits: boolean; open: boolean }) {
      const ref = useTrayMotion(shown, enters, exits);
      seenRefs.push(ref);
      if (!open) return null;
      return createElement("section", { ref, className: "acpmux-running-tray" }, "tray");
    }

    try {
      act(() => root.render(createElement(Card, { enters: true, exits: true, open: true })));
      const section = host.querySelector("section")!;
      expect(section.hasAttribute(TRAY_ENTER_ATTR)).toBe(true);

      // Flipping exits to false keeps ref callback identity identical (no detach/reattach).
      act(() => root.render(createElement(Card, { enters: false, exits: false, open: true })));
      expect(seenRefs[0]).toBe(seenRefs[1]);

      // Unmounting after exits=false creates no ghost copy.
      act(() => root.render(createElement(Card, { enters: false, exits: false, open: false })));
      expect(host.querySelector(`.${TRAY_GHOST}`)).toBeNull();

      act(() => root.unmount());
    } finally {
      dom.window.Element.prototype.animate = origAnimate;
    }
  });
});
