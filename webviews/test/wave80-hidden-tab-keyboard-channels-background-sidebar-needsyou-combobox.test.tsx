import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act, useState, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { QueryClientProvider } from "@tanstack/react-query";
import { installDom } from "../src/pages/settings/testDom";
import { settleReact } from "./support/domTeardown";

const restore = installDom();
afterAll(() => restore());

const { renderCard, renderPage, settle } = await import("../src/pages/settings/testing");
const { useStore } = await import("../src/pages/settings/context");
const { revealRow: revealSettingsRow } = await import("../src/pages/settings/keyboard");
const { ChannelsCard } = await import("../src/pages/settings/components/ChannelsCard");
const { SidebarSearchResults } = await import("../src/pages/settings/components/SidebarSearchResults");
const { NeedsYouPanel } = await import("../src/agent-session/acpmux/needsYou/NeedsYou");
const { Combobox, revealRow: revealComboboxRow } = await import("../src/ui/Combobox");
const { UiProvider } = await import("../src/ui/UiProvider");

import type { SidebarSearchModel } from "../src/pages/settings/components/sidebarSearch";
import type { NeedsYouItem } from "../src/agent-session/acpmux/needsYou/model";
import type { NeedsYouActions } from "../src/agent-session/acpmux/needsYou/NeedsYou";

function dispatchVisibility(doc: Document, hidden: boolean): void {
  Object.defineProperty(doc, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(doc, "visibilityState", { value: hidden ? "hidden" : "visible", configurable: true });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return <QueryClientProvider client={store.queryClient}>{children}</QueryClientProvider>;
}

let mountedRoot: Root | null = null;
let mountedHost: HTMLElement | null = null;

afterEach(async () => {
  dispatchVisibility(document, false);
  if (mountedRoot) {
    await act(async () => {
      mountedRoot?.unmount();
    });
    mountedRoot = null;
  }
  mountedHost?.remove();
  mountedHost = null;
  await settleReact();
});

describe("Wave 80: hidden-tab layout and reveal guards", () => {
  test("settings/keyboard revealRow defers scrollIntoView while hidden, focuses with preventScroll, and supersedes prior reveals", () => {
    const host = document.createElement("div");
    const row1 = document.createElement("div");
    const row2 = document.createElement("div");
    const ctrlWrap = document.createElement("div");
    ctrlWrap.className = "row-control";
    const btn = document.createElement("button");
    ctrlWrap.append(btn);
    row2.append(ctrlWrap);
    host.append(row1, row2);
    document.body.append(host);
    mountedHost = host;

    const scrolls: string[] = [];
    row1.scrollIntoView = () => scrolls.push("row1");
    row2.scrollIntoView = () => scrolls.push("row2");

    const focusOpts: Array<FocusOptions | undefined> = [];
    const origFocus = btn.focus.bind(btn);
    btn.focus = (opts?: FocusOptions) => {
      focusOpts.push(opts);
      origFocus(opts);
    };

    dispatchVisibility(document, true);
    revealSettingsRow(row1);
    revealSettingsRow(row2);

    expect(scrolls).toEqual([]);
    expect(focusOpts).toEqual([{ preventScroll: true }]);

    dispatchVisibility(document, false);
    expect(scrolls).toEqual(["row2"]);

    // Returned cleanup cancels a pending hidden reveal
    dispatchVisibility(document, true);
    const stop1 = revealSettingsRow(row1);
    stop1?.();
    dispatchVisibility(document, false);
    expect(scrolls).toEqual(["row2"]);

    // revealRow(null) also cancels any pending hidden reveal on the document
    dispatchVisibility(document, true);
    revealSettingsRow(row1);
    revealSettingsRow(null);
    dispatchVisibility(document, false);
    expect(scrolls).toEqual(["row2"]);
  });

  test("ChannelsCard defers scrollIntoView while hidden and replays on repeat focus keys", async () => {
    dispatchVisibility(document, true);
    const scrolls: Array<ScrollIntoViewOptions | boolean | undefined> = [];
    const origSiv = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function (arg?: boolean | ScrollIntoViewOptions) {
      if ((this as HTMLElement).dataset.card === "channels") scrolls.push(arg);
    };

    let updateFocus!: (next: string) => void;
    function Harness() {
      const [focusKey, setFocusKey] = useState("channels:1");
      updateFocus = setFocusKey;
      return (
        <WithQuery>
          <ChannelsCard focus={focusKey} />
        </WithQuery>
      );
    }

    const page = await renderCard(<Harness />);
    try {
      await settle();
      expect(scrolls).toEqual([]);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toEqual([{ block: "start" }]);

      // Re-hide and bump focus trigger key: channels:2 should defer until visible again
      dispatchVisibility(document, true);
      await act(async () => {
        updateFocus("channels:2");
      });
      await settle();
      expect(scrolls).toEqual([{ block: "start" }]);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toEqual([{ block: "start" }, { block: "start" }]);
    } finally {
      HTMLElement.prototype.scrollIntoView = origSiv;
      page.unmount();
    }
  });

  test("BackgroundShelf defers measureAndLock while hidden and locks on visible return", async () => {
    const page = await renderPage({
      path: "/settings/appearance",
      mock: { values: { "appearance.background": "none" } },
    });
    try {
      await act(async () => {
        page.provider.setHost({
          ...page.provider.host,
          backdrops: [
            {
              id: "desktop",
              title: "Desktop Wallpaper",
              attribution: "",
              collection: "apple",
              collection_title: "Apple",
            },
            { id: "b1", title: "Backdrop 1", attribution: "", collection: "calm", collection_title: "Calm" },
            { id: "b2", title: "Backdrop 2", attribution: "", collection: "calm", collection_title: "Calm" },
          ],
        });
      });
      await settle();
      const viewMore = page.container.querySelector<HTMLButtonElement>("[data-bg-shelf-toggle]");
      expect(viewMore).not.toBeNull();

      let rectReads = 0;
      const origRect = viewMore!.getBoundingClientRect.bind(viewMore);
      viewMore!.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          top: 200,
          bottom: 230,
          left: 40,
          right: 440,
          width: 400,
          height: 30,
          x: 40,
          y: 200,
          toJSON: () => ({}),
        };
      };

      dispatchVisibility(document, true);
      await act(async () => {
        viewMore!.click();
      });
      await settle();
      expect(rectReads).toBe(0);

      // Resize while still hidden must not trigger measurement
      await act(async () => {
        window.dispatchEvent(new window.Event("resize"));
      });
      expect(rectReads).toBe(0);

      // Visible return flushes the deferred initial lock
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(rectReads).toBeGreaterThan(0);
      viewMore!.getBoundingClientRect = origRect;
    } finally {
      page.unmount();
    }
  });

  test("SidebarSearchResults defers scrollIntoView on keyboard step while hidden and replays on visible return", async () => {
    const model: SidebarSearchModel = {
      sections: [
        {
          header: { kind: "page", id: "general", title: "General", symbol: "gear", section: "general" },
          headerIndex: 0,
          children: [
            {
              index: 1,
              item: { kind: "row", id: "row-1", key: "updates.channel", title: "Channel", section: "general" },
            },
          ],
        },
      ],
      items: [
        { kind: "page", id: "general", title: "General", symbol: "gear", section: "general" },
        { kind: "row", id: "row-1", key: "updates.channel", title: "Channel", section: "general" },
      ],
      defaultActiveIndex: 0,
      totalCount: 2,
    };

    const scrolls: number[] = [];
    const origSiv = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function () {
      const idx = (this as HTMLElement).dataset.searchIndex;
      if (idx !== undefined) scrolls.push(Number(idx));
    };

    try {
      const host = document.createElement("div");
      document.body.append(host);
      mountedHost = host;
      mountedRoot = createRoot(host);

      dispatchVisibility(document, true);
      await act(async () => {
        mountedRoot!.render(
          <SidebarSearchResults
            query="chan"
            model={model}
            activeIndex={1}
            scrollStep={1}
            selectedId={null}
            onSelect={() => {}}
            onHover={() => {}}
          />,
        );
      });
      expect(scrolls).toEqual([]);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toEqual([1]);
    } finally {
      HTMLElement.prototype.scrollIntoView = origSiv;
    }
  });

  test("NeedsYouPanel defers focused row scrollIntoView while hidden and replays on visible return", async () => {
    const item: NeedsYouItem = {
      id: "ask-focus-1",
      kind: "approval",
      sessionId: "chat-1",
      who: { name: "Claude", chief: false },
      ask: "Allow command?",
      answers: [{ id: "allow", label: "Allow", tone: "allow" }],
    };
    const actions: NeedsYouActions = {
      answer: () => Promise.resolve(),
      goTo: () => {},
      ask: () => Promise.resolve(),
    };

    const scrolls: string[] = [];
    const origSiv = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function () {
      if ((this as HTMLElement).classList.contains("acpmux-needs-you-item")) {
        scrolls.push("row");
      }
    };

    try {
      const host = document.createElement("div");
      document.body.append(host);
      mountedHost = host;
      mountedRoot = createRoot(host);

      dispatchVisibility(document, true);
      await act(async () => {
        mountedRoot!.render(<NeedsYouPanel items={[item]} actions={actions} focus="ask-focus-1" />);
      });
      expect(scrolls).toEqual([]);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toEqual(["row"]);
    } finally {
      HTMLElement.prototype.scrollIntoView = origSiv;
    }
  });

  test("Combobox revealRow defers while hidden and pauses mid-retry rAF without burning framesLeft", () => {
    const list = document.createElement("div");
    const row = document.createElement("div");
    list.append(row);
    document.body.append(list);
    mountedHost = list;

    let clientHeight = 200;
    Object.defineProperty(list, "clientHeight", { get: () => clientHeight, configurable: true });
    Object.defineProperty(list, "scrollHeight", { get: () => 800, configurable: true });
    let rectReads = 0;
    list.getBoundingClientRect = () => {
      rectReads += 1;
      return { top: 0, bottom: 200, left: 0, right: 300, width: 300, height: 200, x: 0, y: 0, toJSON: () => ({}) };
    };
    row.getBoundingClientRect = () => {
      rectReads += 1;
      return { top: 400, bottom: 440, left: 0, right: 300, width: 300, height: 40, x: 0, y: 400, toJSON: () => ({}) };
    };

    // Case 1: called while hidden -> zero layout reads until visible
    dispatchVisibility(document, true);
    revealComboboxRow(row, list);
    expect(rectReads).toBe(0);
    expect(list.scrollTop).toBe(0);

    dispatchVisibility(document, false);
    expect(rectReads).toBe(2);
    expect(list.scrollTop).toBe(320);

    // Case 2: visible with clientHeight=0 schedules rAF; hiding cancels rAF and preserves framesLeft=1
    list.scrollTop = 0;
    rectReads = 0;
    clientHeight = 0;
    const rafQueue = new Map<number, FrameRequestCallback>();
    let nextId = 1;
    let cancelledIds: number[] = [];
    const origRaf = window.requestAnimationFrame;
    const origCaf = window.cancelAnimationFrame;
    window.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      rafQueue.set(id, cb);
      return id;
    };
    window.cancelAnimationFrame = (id: number) => {
      cancelledIds.push(id);
      rafQueue.delete(id);
    };

    try {
      revealComboboxRow(row, list, 1);
      expect(rafQueue.size).toBe(1);
      const scheduledId = [...rafQueue.keys()][0]!;

      // Hide before rAF fires -> cancels rAF and does NOT burn framesLeft
      dispatchVisibility(document, true);
      expect(cancelledIds).toContain(scheduledId);
      expect(rafQueue.size).toBe(0);

      // Return visible with layout now ready -> centers immediately without needing another rAF
      clientHeight = 200;
      dispatchVisibility(document, false);
      expect(rectReads).toBe(2);
      expect(list.scrollTop).toBe(320);

      // Case 3: cancelling the returned handle after hiding mid-retry prevents replay on visible return
      list.scrollTop = 0;
      rectReads = 0;
      clientHeight = 0;
      const stopRetry = revealComboboxRow(row, list, 1);
      dispatchVisibility(document, true);
      stopRetry();
      clientHeight = 200;
      dispatchVisibility(document, false);
      expect(rectReads).toBe(0);
      expect(list.scrollTop).toBe(0);
    } finally {
      window.requestAnimationFrame = origRaf;
      window.cancelAnimationFrame = origCaf;
    }
  });

  test("Combobox inline keepHeight skips getBoundingClientRect while hidden and measures on visible return", async () => {
    const host = document.createElement("div");
    document.body.append(host);
    mountedHost = host;
    mountedRoot = createRoot(host);

    let listRectReads = 0;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if ((this as HTMLElement).classList?.contains("ui-combobox-list")) {
        listRectReads += 1;
        return { top: 0, bottom: 180, left: 0, right: 300, width: 300, height: 180, x: 0, y: 0, toJSON: () => ({}) };
      }
      return origRect.call(this);
    };

    try {
      dispatchVisibility(document, true);
      await act(async () => {
        mountedRoot!.render(
          <UiProvider container={host}>
            <Combobox
              inline
              keepHeight
              label="Test"
              suggestions={["alpha", "beta"]}
              onQuery={() => {}}
              onSubmit={() => {}}
              onCancel={() => {}}
            />
          </UiProvider>,
        );
      });
      expect(listRectReads).toBe(0);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(listRectReads).toBeGreaterThan(0);
    } finally {
      HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });
});
