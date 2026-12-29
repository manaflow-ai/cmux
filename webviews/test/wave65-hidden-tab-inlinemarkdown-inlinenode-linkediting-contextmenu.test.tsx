import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { TextSelection } from "@milkdown/kit/prose/state";
import type { EditorView } from "prosemirror-view";
import type { UiVirtualAnchor } from "../src/ui/Popover";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";

describe("Wave 65 hidden-tab guards", () => {
  let dom: JSDOM;
  let roots: Root[] = [];
  const savedGlobals: Array<[string, PropertyDescriptor | undefined]> = [];

  const installGlobal = (name: string, value: unknown) => {
    savedGlobals.push([name, Object.getOwnPropertyDescriptor(globalThis, name)]);
    Object.defineProperty(globalThis, name, {
      configurable: true,
      writable: true,
      value,
    });
  };

  const setPageHidden = (hidden: boolean) => {
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "1");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
  };

  const flushMutations = async () => {
    await act(async () => {
      await Promise.resolve();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  };

  const createHost = () => {
    const host = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    roots.push(root);
    return { host, root };
  };

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    for (const key of [
      "window",
      "document",
      "navigator",
      "HTMLElement",
      "Element",
      "Node",
      "Text",
      "Range",
      "DOMParser",
      "MutationObserver",
      "Event",
      "MouseEvent",
      "KeyboardEvent",
      "requestAnimationFrame",
      "cancelAnimationFrame",
    ]) {
      installGlobal(key, (dom.window as unknown as Record<string, unknown>)[key]);
    }
    installGlobal("getComputedStyle", dom.window.getComputedStyle.bind(dom.window));
    installGlobal(
      "DOMRect",
      class FakeDOMRect {
        x: number;
        y: number;
        width: number;
        height: number;
        left: number;
        top: number;
        right: number;
        bottom: number;
        constructor(x = 0, y = 0, width = 0, height = 0) {
          this.x = x;
          this.y = y;
          this.width = width;
          this.height = height;
          this.left = x;
          this.top = y;
          this.right = x + width;
          this.bottom = y + height;
        }
        static fromRect(rect: { x?: number; y?: number; width?: number; height?: number } = {}) {
          return new FakeDOMRect(rect.x ?? 0, rect.y ?? 0, rect.width ?? 0, rect.height ?? 0);
        }
        toJSON() {
          return { x: this.x, y: this.y, width: this.width, height: this.height };
        }
      },
    );
    roots = [];
  });

  afterEach(async () => {
    for (const root of roots) {
      await act(async () => {
        root.unmount();
      });
    }
    roots = [];
    for (let i = savedGlobals.length - 1; i >= 0; i -= 1) {
      const [name, desc] = savedGlobals[i]!;
      if (desc) Object.defineProperty(globalThis, name, desc);
      else delete (globalThis as Record<string, unknown>)[name];
    }
    savedGlobals.length = 0;
    dom.window.close();
  });

  test("renderInline footnote jump skips hidden scrollIntoView and runs when visible", async () => {
    const { renderInline } = await import("../src/agent-session/acpmux/conversation/inlineMarkdown");
    const note = dom.window.document.createElement("div");
    note.id = "fn-note-1";
    dom.window.document.body.appendChild(note);

    let scrollCalls = 0;
    note.scrollIntoView = () => {
      scrollCalls += 1;
    };

    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <div>
          {renderInline("Read more[^1]", {
            notes: {
              numbers: new Map([["1", 1]]),
              anchor: (id) => `fn-note-${id}`,
            },
          })}
        </div>,
      );
    });
    const btn = host.querySelector<HTMLButtonElement>("sup.cv-fnref button")!;
    expect(btn).not.toBeNull();

    setPageHidden(true);
    await act(async () => {
      btn.click();
    });
    expect(scrollCalls).toBe(0);

    setPageHidden(false);
    await act(async () => {
      btn.click();
    });
    expect(scrollCalls).toBe(1);
  });

  test("dropOnChip returns false immediately without hitting elementFromPoint while page is hidden", async () => {
    const { dropOnChip } = await import("../src/agent-session/acpmux/composer/inlineNode");
    const domEl = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(domEl);

    let pointReads = 0;
    (dom.window.document as unknown as { elementFromPoint: () => null }).elementFromPoint = () => {
      pointReads += 1;
      return null;
    };

    const fakeView = {
      dom: domEl,
      dragging: { node: {} },
    } as unknown as EditorView;
    const fakeEvent = { clientX: 50, clientY: 20, preventDefault: () => {} } as unknown as DragEvent;

    setPageHidden(true);
    expect(dropOnChip(fakeView, fakeEvent, true)).toBe(false);
    expect(pointReads).toBe(0);
  });

  test("LinkEditing rangeAnchor caches last visible rect and skips coordsAtPos/gBCR while hidden", async () => {
    const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
    const rects = () => Object.assign([box()], { item: () => box() });
    (dom.window.Range.prototype as unknown as Record<string, unknown>).getClientRects = rects;
    (dom.window.Range.prototype as unknown as Record<string, unknown>).getBoundingClientRect = box;
    (dom.window.Element.prototype as unknown as Record<string, unknown>).getClientRects = rects;
    (dom.window.Element.prototype as unknown as Record<string, unknown>).getBoundingClientRect = box;

    const { MarkdownEditor } = await import("../src/pages/markdown/editor");
    const rootEl = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(rootEl);
    const editor = new MarkdownEditor({
      root: rootEl,
      host: {
        openLink: () => {},
        imageURL: (src) => src,
        label: (key) => key,
        links: {
          resolved: (path) => ({ exists: true, path: `/w/${path}`, kind: "markdown" }),
          requestLinks: () => {},
          linkLabel: (key) => key,
          copyText: async () => {},
        },
      },
    });
    try {
      await editor.create();
      editor.load("Check [docs](https://example.com) now.");
      const view = editor.editorView()!;
      let linkPos = -1;
      view.state.doc.descendants((node, pos) => {
        if (linkPos >= 0) return false;
        if (node.isText && node.text?.includes("docs")) linkPos = pos + 1;
        return linkPos < 0;
      });
      expect(linkPos).toBeGreaterThan(0);

      editor.focus();
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, linkPos)));
      const viewBubble = editor.overlays.getState().bubble;
      expect(viewBubble).not.toBeNull();
      viewBubble!.edit();
      const bubble = editor.overlays.getState().bubble;
      expect(bubble?.mode).toBe("edit");

      let coordsCalls = 0;
      view.coordsAtPos = () => {
        coordsCalls += 1;
        return { left: 40, top: 80, right: 120, bottom: 100 };
      };

      setPageHidden(false);
      const anchor = bubble!.anchor as UiVirtualAnchor;
      const visibleRect = anchor.getBoundingClientRect();
      expect(visibleRect.left).toBe(40);
      expect(visibleRect.top).toBe(80);
      expect(coordsCalls).toBe(2);

      // While hidden, rangeAnchor returns the cached rect without calling coordsAtPos.
      setPageHidden(true);
      const hiddenRect = anchor.getBoundingClientRect();
      expect(hiddenRect.left).toBe(40);
      expect(hiddenRect.top).toBe(80);
      expect(coordsCalls).toBe(2);
    } finally {
      await editor.destroy();
    }
  });

  test("ContextMenu ignores hidden opens/keyboard relay and closes open menu on hide", async () => {
    const { ContextMenu } = await import("../src/ui/ContextMenu");
    const items = [{ id: "copy", label: "Copy", onSelect: () => {} }];
    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <ContextMenu items={items}>
          <button type="button" className="target-btn">
            Target
          </button>
        </ContextMenu>,
      );
    });
    const btn = host.querySelector<HTMLButtonElement>("button.target-btn")!;
    expect(btn).not.toBeNull();

    let btnReads = 0;
    btn.getBoundingClientRect = () => {
      btnReads += 1;
      return {
        left: 20,
        top: 30,
        right: 100,
        bottom: 54,
        width: 80,
        height: 24,
        x: 20,
        y: 30,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Hidden right-click and Shift+F10 do not open menu or read layout.
    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      btn.dispatchEvent(
        new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 30, clientY: 40 }),
      );
      btn.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, key: "F10", shiftKey: true }),
      );
    });
    expect(dom.window.document.querySelector('[role="menu"]')).toBeNull();
    expect(btnReads).toBe(0);

    // Visible right-click opens menu; hiding page dismisses it cleanly.
    setPageHidden(false);
    await flushMutations();
    await act(async () => {
      btn.dispatchEvent(
        new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 30, clientY: 40 }),
      );
    });
    await flushMutations();
    expect(dom.window.document.querySelector('[role="menu"]')).not.toBeNull();

    setPageHidden(true);
    await flushMutations();
    expect(dom.window.document.querySelector('[role="menu"]')).toBeNull();
  });
});
