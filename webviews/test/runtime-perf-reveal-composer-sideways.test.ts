// l10n-allow-file: unit test fixtures for runtime perf optimizations.
import { describe, expect, test } from "bun:test";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import { JSDOM } from "jsdom";
import { INLINE_NODE } from "../src/agent-session/acpmux/composer/inlineNode";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { entranceAllowed, installRevealSettle, pageAway } = await importWithDom(
  () => import("../src/agent-session/shared/pageReveal"),
);
const { watchStalledEntrances } = await importWithDom(
  () => import("../src/agent-session/acpmux/conversation/entranceClock"),
);
const { fieldGrowth } = await importWithDom(() => import("../src/agent-session/acpmux/composer/fieldGrowth"));
const { inlineCaretPlugin } = await importWithDom(() => import("../src/agent-session/acpmux/composer/inlineCaret"));
const { mentionChipsPlugin } = await importWithDom(() => import("../src/agent-session/acpmux/composer/mentionChips"));
const { watchSideways } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/sideways"));

describe("pageReveal and entranceClock honor data-cmux-page-hidden on parked tabs", () => {
  test("toggling data-cmux-page-hidden while visibilityState stays visible blocks entrances, finishes finite animations, and settles on return", async () => {
    const dom = new JSDOM("<!doctype html>", { pretendToBeVisual: true });
    const { window } = dom;
    const doc = window.document;
    try {
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      type FakeAnim = {
        playState: AnimationPlayState;
        finished: number;
        effect: { getComputedTiming(): { endTime: number } };
        finish(): void;
      };
      const animations: FakeAnim[] = [];
      const addAnim = (endTime: number) => {
        const anim: FakeAnim = {
          playState: "running",
          finished: 0,
          effect: { getComputedTiming: () => ({ endTime }) },
          finish() {
            anim.finished += 1;
            anim.playState = "finished";
          },
        };
        animations.push(anim);
        return anim;
      };
      (doc as unknown as { getAnimations: () => FakeAnim[] }).getAnimations = () => animations;

      const frames: Array<() => void> = [];
      window.requestAnimationFrame = (cb: FrameRequestCallback) => frames.push(() => cb(0));
      const flushFrame = () => {
        for (const fn of frames.splice(0)) fn();
      };

      installRevealSettle(doc);
      expect(pageAway(doc)).toBe(false);
      expect(entranceAllowed(doc)).toBe(true);

      const finite = addAnim(180);
      const spinner = addAnim(Number.POSITIVE_INFINITY);

      // Park tab via data-cmux-page-hidden while visibilityState remains "visible".
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      expect(pageAway(doc)).toBe(true);
      expect(entranceAllowed(doc)).toBe(false);
      await Promise.resolve();
      expect(finite.finished).toBe(1);
      expect(spinner.finished).toBe(0);

      // Late finite animation started while parked finishes on reveal.
      const late = addAnim(180);
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(late.finished).toBe(1);
      expect(pageAway(doc)).toBe(true);
      expect(entranceAllowed(doc)).toBe(false);

      flushFrame();
      expect(entranceAllowed(doc)).toBe(false);
      flushFrame();
      expect(pageAway(doc)).toBe(false);
      expect(entranceAllowed(doc)).toBe(true);
    } finally {
      window.close();
    }
  });

  test("watchStalledEntrances skips arming while hidden and stops if page hides before firing", () => {
    const dom = new JSDOM("<!doctype html>");
    const { window } = dom;
    const doc = window.document;
    try {
      let getAnimationsCalls = 0;
      (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
        getAnimationsCalls += 1;
        return [];
      };
      const queued: Array<() => void> = [];
      const timers = { later: (run: () => void) => void queued.push(run) };

      // Hidden via attribute: never arms a polling timer.
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      watchStalledEntrances(doc, timers);
      expect(queued.length).toBe(0);

      // Visible: arms once, then stops without calling getAnimations if parked before tick fires.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      watchStalledEntrances(doc, timers);
      expect(queued.length).toBe(1);

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      queued.shift()!();
      expect(getAnimationsCalls).toBe(0);
      expect(queued.length).toBe(0);
    } finally {
      window.close();
    }
  });
});

describe("composer keydown hot-path plugins avoid full DOM scans on plain-text typing", () => {
  test("fieldGrowth, inlineCaret, and mentionChips avoid querySelectorAll and closest walks during plain-text typing and still track inline attachments", async () => {
    const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    class StubResizeObserver {
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Node: window.Node,
      Element: window.Element,
      MutationObserver: window.MutationObserver,
      ResizeObserver: StubResizeObserver,
      CustomEvent: window.CustomEvent,
      requestAnimationFrame: (cb: FrameRequestCallback) => window.setTimeout(() => cb(0), 0),
      cancelAnimationFrame: (id: number) => window.clearTimeout(id),
      getComputedStyle: window.getComputedStyle.bind(window),
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);

    try {
      const { EditorView } = await import("@milkdown/kit/prose/view");
      const schema = new Schema({
        nodes: {
          doc: { content: "paragraph+" },
          paragraph: { content: "(text | inline_attachment)*", toDOM: () => ["p", 0] },
          text: {},
          [INLINE_NODE]: {
            inline: true,
            atom: true,
            attrs: { id: { default: "" } },
            toDOM: (node) => ["span", { "data-inline-attachment": node.attrs.id as string }],
          },
        },
      });

      const composerBox = window.document.createElement("div");
      composerBox.className = "acpmux-composer-box";
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      field.style.height = "40px";
      composerBox.append(field);
      window.document.body.append(composerBox);

      field.getBoundingClientRect = () => new window.DOMRect(0, 0, 500, 40);

      let computedStyleCalls = 0;
      const origGetComputedStyle = window.getComputedStyle.bind(window);
      window.getComputedStyle = ((el: Element, pseudo?: string | null) => {
        if (el === field) computedStyleCalls += 1;
        return origGetComputedStyle(el, pseudo);
      }) as typeof window.getComputedStyle;

      const view = new EditorView(field, {
        state: EditorState.create({
          schema,
          plugins: [fieldGrowth(() => false), inlineCaretPlugin(), mentionChipsPlugin()],
        }),
      });

      let qsaInlineCalls = 0;
      const origQsa = view.dom.querySelectorAll.bind(view.dom);
      view.dom.querySelectorAll = ((selector: string) => {
        if (selector.includes("data-inline-attachment")) qsaInlineCalls += 1;
        return origQsa(selector);
      }) as typeof view.dom.querySelectorAll;

      let closestCalls = 0;
      const origClosest = view.dom.closest.bind(view.dom);
      view.dom.closest = ((selector: string) => {
        if (selector.includes("data-composer-v2") || selector.includes("acpmux-composer-box")) closestCalls += 1;
        return origClosest(selector);
      }) as typeof view.dom.closest;

      // Reset counters after mount.
      qsaInlineCalls = 0;
      closestCalls = 0;
      computedStyleCalls = 0;

      // Type 20 plain-text keystrokes: zero inline-attachment DOM scans, zero closest walks, zero getComputedStyle on field.
      for (let i = 0; i < 20; i += 1) {
        view.dispatch(view.state.tr.insertText("a"));
      }
      expect(qsaInlineCalls).toBe(0);
      expect(closestCalls).toBe(0);
      expect(computedStyleCalls).toBe(0);

      // Toggle data-composer-v2 on the cached composer box: mentionChips notices without closest().
      composerBox.setAttribute("data-composer-v2", "halo");
      view.dispatch(view.state.tr.insertText(" @file.ts"));
      expect(closestCalls).toBe(0);
      await Promise.resolve();
      expect(view.dom.querySelector(".acpmux-mention-chip")).not.toBeNull();

      // Insert an actual inline_attachment node: fieldGrowth + inlineCaret DO scan to observe it.
      const attachmentNode = schema.nodes[INLINE_NODE]!.create({ id: "img-1" });
      view.dispatch(view.state.tr.insert(view.state.selection.head, attachmentNode));
      expect(qsaInlineCalls).toBeGreaterThan(0);

      // Remove the inline_attachment node, then resume plain-text typing: returns to 0 scans.
      view.dispatch(view.state.tr.delete(1, view.state.doc.content.size - 1));
      qsaInlineCalls = 0;
      for (let i = 0; i < 5; i += 1) {
        view.dispatch(view.state.tr.insertText("b"));
      }
      expect(qsaInlineCalls).toBe(0);

      view.destroy();
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });
});

describe("watchSideways avoids querySelectorAll(*) and closest([data-code]) on streaming token mutations", () => {
  test("streaming leaf spans into and out of a plain sideways container performs zero querySelectorAll(*) and zero closest([data-code]) walks", async () => {
    const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const doc = window.document;
    try {
      const container = doc.createElement("pre");
      doc.body.append(container);
      let contentWidth = 300;
      Object.defineProperties(container, {
        clientWidth: { get: () => 300 },
        scrollWidth: { get: () => contentWidth },
        scrollLeft: { get: () => 0 },
      });

      const stop = watchSideways(container);
      expect(container.hasAttribute("data-more-right")).toBe(false);

      let qsaStarCalls = 0;
      let closestCodeCalls = 0;
      const origQsa = window.Element.prototype.querySelectorAll;
      const origClosest = window.Element.prototype.closest;
      window.Element.prototype.querySelectorAll = function (selector: string) {
        if (selector === "*") qsaStarCalls += 1;
        return origQsa.call(this, selector);
      };
      window.Element.prototype.closest = function (selector: string) {
        if (selector === "[data-code]") closestCodeCalls += 1;
        return origClosest.call(this, selector);
      };

      try {
        contentWidth = 720;
        const added: HTMLSpanElement[] = [];
        for (let i = 0; i < 50; i += 1) {
          const span = doc.createElement("span");
          span.textContent = `token-${i} `;
          container.append(span);
          added.push(span);
        }
        await Promise.resolve();
        for (const span of added.slice(0, 25)) span.remove();
        await Promise.resolve();
        await new Promise<void>((resolve) => window.requestAnimationFrame(() => resolve()));

        expect(qsaStarCalls).toBe(0);
        expect(closestCodeCalls).toBe(0);
        expect(container.hasAttribute("data-more-right")).toBe(true);
        expect(container.hasAttribute("data-cmux-sideways")).toBe(true);

        // Nested [data-code] box is still discovered and cleaned up when mounted dynamically.
        const wrapper = doc.createElement("div");
        const codeBox = doc.createElement("div");
        codeBox.setAttribute("data-code", "");
        Object.defineProperties(codeBox, {
          clientWidth: { get: () => 200 },
          scrollWidth: { get: () => 600 },
          scrollLeft: { get: () => 0 },
          clientHeight: { get: () => 100 },
          scrollHeight: { get: () => 100 },
          scrollTop: { get: () => 0 },
        });
        wrapper.append(codeBox);
        container.append(wrapper);
        await Promise.resolve();
        await new Promise<void>((resolve) => window.requestAnimationFrame(() => resolve()));
        expect(codeBox.hasAttribute("data-more-right")).toBe(true);
        expect(qsaStarCalls).toBe(0);

        wrapper.remove();
        await Promise.resolve();
        expect(qsaStarCalls).toBe(0);
      } finally {
        window.Element.prototype.querySelectorAll = origQsa;
        window.Element.prototype.closest = origClosest;
        stop();
      }
    } finally {
      window.close();
    }
  });
});
