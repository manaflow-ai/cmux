import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { installVirtualSizes } from "./support/virtualSizes";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "Document",
  "ShadowRoot",
  "customElements",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "FocusEvent",
  "getComputedStyle",
  "localStorage",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let host: HTMLDivElement | null = null;

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function dispatchVisibility(doc: Document, hidden: boolean): void {
  Object.defineProperty(doc, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(doc, "visibilityState", { value: hidden ? "hidden" : "visible", configurable: true });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Document: win.Document,
    ShadowRoot: win.ShadowRoot,
    customElements: win.customElements,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    localStorage: win.localStorage,
    ResizeObserver: StubResizeObserver,
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(0), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = keys.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  dispatchVisibility(document, false);
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  host?.remove();
  host = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

const { SourceMenu } = await import("../src/DiffToolbar");
const { createDiffViewerLabelResolver } = await import("../src/labels");
const { ConversationList } = await import("../src/pages/home-channels/ConversationList");
const { StashPage } = await import("../src/pages/stash/StashPage");
const { StashStore } = await import("../src/pages/stash/store");
const { MockStashProvider } = await import("../src/pages/stash/mockProvider");
const { UiProvider } = await import("../src/ui/UiProvider");
const { CloudRepositoryPicker } = await import("../src/agent-session/acpmux/session-info/CloudRepositoryPicker");
const { UpdatedCard } = await import("../src/pages/changelog/UpdateSurfaces");

import type { Strings } from "../src/pages/shared/i18n";
import type { HomeConversation } from "../src/pages/home-channels/types";
import type { UpdateHighlights } from "../src/pages/changelog/updateHighlights";

const STRINGS: Strings = {
  language: "en",
  t: (key: string) => key,
  format: (key: string) => key,
} as unknown as Strings;

describe("Wave 81: pre-paint popover anchoring and hidden-tab layout guards", () => {
  test("DiffToolbar SourceMenu defers popover anchoring while hidden and coalesces resize/scroll into one rAF", async () => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    await act(async () => {
      root!.render(
        <SourceMenu
          additions={4}
          deletions={1}
          label={createDiffViewerLabelResolver(undefined, { language: "en" })}
          model={{
            sections: [
              [
                {
                  id: "uncommitted",
                  labelKey: "sourceUncommitted",
                  target: { kind: "url", url: "#uncommitted" },
                  checked: true,
                },
              ],
            ],
            selected: {
              id: "uncommitted",
              labelKey: "sourceUncommitted",
              target: { kind: "url", url: "#uncommitted" },
              checked: true,
            },
          }}
          onSelect={() => {}}
        />,
      );
    });

    const pill = host.querySelector<HTMLButtonElement>("button")!;
    expect(pill).not.toBeNull();
    let rectReads = 0;
    pill.getBoundingClientRect = () => {
      rectReads += 1;
      return { top: 10, bottom: 38, left: 20, right: 160, width: 140, height: 28, x: 20, y: 10, toJSON: () => ({}) };
    };

    const rafQueue = new Map<number, FrameRequestCallback>();
    let nextId = 1;
    const origRaf = window.requestAnimationFrame;
    const origCaf = window.cancelAnimationFrame;
    window.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      rafQueue.set(id, cb);
      return id;
    };
    window.cancelAnimationFrame = (id: number) => {
      rafQueue.delete(id);
    };

    try {
      // Open while hidden -> zero getBoundingClientRect calls and zero rAFs
      dispatchVisibility(document, true);
      await act(async () => {
        pill.click();
      });
      expect(rectReads).toBe(0);

      // Resize/scroll while hidden -> still zero layout reads and zero rAFs
      await act(async () => {
        window.dispatchEvent(new window.Event("resize"));
        window.dispatchEvent(new window.Event("scroll"));
      });
      expect(rectReads).toBe(0);
      expect(rafQueue.size).toBe(0);

      // Return visible -> anchors immediately
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(rectReads).toBe(1);

      // Multiple resize + scroll events while visible coalesce into a single rAF
      await act(async () => {
        window.dispatchEvent(new window.Event("resize"));
        window.dispatchEvent(new window.Event("scroll"));
        window.dispatchEvent(new window.Event("resize"));
      });
      expect(rafQueue.size).toBe(1);
      expect(rectReads).toBe(1);

      await act(async () => {
        const callbacks = Array.from(rafQueue.values());
        rafQueue.clear();
        for (const cb of callbacks) cb(0);
      });
      expect(rectReads).toBe(2);
    } finally {
      window.requestAnimationFrame = origRaf;
      window.cancelAnimationFrame = origCaf;
    }
  });

  test("ConversationList skips offsetHeight reads and defers selected-row scrollToIndex while hidden", async () => {
    installVirtualSizes(dom.window, (el: HTMLElement) => (el.classList.contains("lg-list-rows") ? 400 : 44));
    let offsetReads = 0;
    const origOffsetDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.dataset?.size) offsetReads += 1;
        return origOffsetDesc?.get ? origOffsetDesc.get.call(this) : 44;
      },
    });

    try {
      host = document.createElement("div");
      document.body.append(host);
      root = createRoot(host);

      const conversations = new Map<string, HomeConversation>();
      for (let i = 0; i < 40; i += 1) {
        const id = `conv-${i}`;
        conversations.set(id, {
          id,
          kind: "channel",
          name: `Channel ${i}`,
          pinned: false,
          unread: false,
          mentions: 0,
          participants: [],
          activityAt: 1_700_000_000_000 - i * 1000,
        } as unknown as HomeConversation);
      }

      dispatchVisibility(document, true);
      await act(async () => {
        root!.render(
          <ConversationList
            conversations={conversations}
            channels={new Set(conversations.keys())}
            people={new Map()}
            activity={new Map()}
            selected="conv-35"
            strings={STRINGS}
            onSelect={() => {}}
            onOpenPalette={() => {}}
            onCompose={() => {}}
            onNewChief={() => {}}
            actions={{
              onPin: () => {},
              onMarkUnread: () => {},
              onMarkRead: () => {},
              onCopyLink: () => {},
            }}
          />,
        );
      });

      const scroller = host.querySelector<HTMLElement>(".lg-list-rows")!;
      expect(offsetReads).toBe(0);
      expect(scroller.scrollTop).toBe(0);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(offsetReads).toBeGreaterThan(0);
      expect(scroller.scrollTop).toBeGreaterThan(0);
    } finally {
      if (origOffsetDesc) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetDesc);
    }
  });

  test("StashPage skips offsetHeight reads while hidden and measures mounted items on visible return", async () => {
    installVirtualSizes(dom.window, (el: HTMLElement) => (el.classList.contains("stash-list") ? 400 : 40));
    let offsetReads = 0;
    const origOffsetDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.dataset?.size) offsetReads += 1;
        return origOffsetDesc?.get ? origOffsetDesc.get.call(this) : 40;
      },
    });

    const provider = new MockStashProvider();
    const store = new StashStore(provider);
    try {
      host = document.createElement("div");
      document.body.append(host);
      root = createRoot(host);

      dispatchVisibility(document, true);
      await act(async () => {
        root!.render(
          <UiProvider container={host!}>
            <StashPage store={store} strings={STRINGS} />
          </UiProvider>,
        );
      });
      await act(async () => {
        await store.start();
      });
      expect(offsetReads).toBe(0);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(offsetReads).toBeGreaterThan(0);
    } finally {
      store.stop();
      if (origOffsetDesc) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetDesc);
    }
  });

  test("CloudRepositoryPicker skips option naturalWidth style reads while hidden and measures on visible return", async () => {
    host = document.createElement("div");
    const anchorBtn = document.createElement("button");
    host.append(anchorBtn);
    document.body.append(host);
    root = createRoot(host);

    const anchorRef = createRef<HTMLElement>();
    (anchorRef as { current: HTMLElement | null }).current = anchorBtn;

    let styleReads = 0;
    const origGcs = window.getComputedStyle.bind(window);
    const wrappedGcs = ((el: Element, pseudo?: string | null) => {
      if (el instanceof HTMLElement && el.classList.contains("acpmux-cloud-repository-option")) {
        styleReads += 1;
      }
      return origGcs(el, pseudo);
    }) as typeof window.getComputedStyle;
    window.getComputedStyle = wrappedGcs;
    scope.getComputedStyle = wrappedGcs;

    let markRequested!: () => void;
    const requested = new Promise<void>((resolve) => {
      markRequested = resolve;
    });
    try {
      dispatchVisibility(document, true);
      await act(async () => {
        root!.render(
          <UiProvider container={host!}>
            <CloudRepositoryPicker
              session="sess-wave81"
              anchor={anchorRef}
              open
              onOpenChange={() => {}}
              onAttached={() => {}}
              request={async () => {
                markRequested();
                return {
                  repos: [{ fullName: "manaflow-ai/cmux", source: "installation" }],
                } as never;
              }}
            />
          </UiProvider>,
        );
      });
      await act(async () => {
        await requested;
        await settleReact();
      });
      expect(document.querySelector(".acpmux-cloud-repository-option")).not.toBeNull();
      expect(styleReads).toBe(0);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(styleReads).toBeGreaterThan(0);
    } finally {
      window.getComputedStyle = origGcs;
      scope.getComputedStyle = origGcs;
    }
  });

  test("UpdateSurfaces UpdatedCard defers preview scrollHeight and rest-height reads while hidden", async () => {
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);

    const data: UpdateHighlights = {
      version: "2.0.0",
      build: "200",
      fromVersion: "1.9.9",
      fromBuild: "199",
      source: "whatsNew",
      language: "en",
      items: [{ id: "1", title: "Zero-shift update", summary: "Hidden tab guard", category: "improved" }],
      moreCount: 0,
      changelog: { from: "1.9.9", to: "2.0.0" },
    };

    let bodyScrollReads = 0;
    const origScrollDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList?.contains("wn-preview-body")) {
          bodyScrollReads += 1;
          return 120;
        }
        return origScrollDesc?.get ? origScrollDesc.get.call(this) : 0;
      },
    });

    let restRectReads = 0;
    const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
    dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList?.contains("wn-card-rest")) {
        restRectReads += 1;
        return { top: 0, bottom: 50, left: 0, right: 240, width: 240, height: 50, x: 0, y: 0, toJSON: () => ({}) };
      }
      return origRect.call(this);
    };

    try {
      dispatchVisibility(document, true);
      await act(async () => {
        root!.render(
          <UpdatedCard
            data={data}
            strings={STRINGS}
            actions={{
              openReleaseNotes: () => {},
              dismiss: () => {},
              share: () => {},
            }}
            previewMode="above"
            previewOpen
          />,
        );
      });
      const card = host.querySelector<HTMLElement>(".wn-updated")!;
      expect(card).not.toBeNull();
      expect(bodyScrollReads).toBe(0);
      expect(restRectReads).toBe(0);
      expect(card.dataset.preview).toBe("closed");

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(bodyScrollReads).toBeGreaterThan(0);
      expect(restRectReads).toBeGreaterThan(0);
      expect(card.style.getPropertyValue("--wn-preview-h")).toBe("120px");
      expect(card.dataset.preview).toBe("open");
    } finally {
      dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
      if (origScrollDesc) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollDesc);
    }
  });
});
