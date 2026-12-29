// l10n-allow-file: test fixtures.
import { QueryClientProvider } from "@tanstack/react-query";
import { createMemoryHistory, type AnyRouter } from "@tanstack/react-router";
import { afterAll, afterEach, describe, expect, jest, test } from "bun:test";
import { act, useRef, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../src/pages/settings/testDom";

const restore = installDom();
afterAll(() => restore());

const { ChatMinimap } = await import("../src/agent-session/acpmux/chatMinimap/ChatMinimap");
const { setChatDisplay } = await import("../src/agent-session/acpmux/chatDisplay");
const { LINK_HOLD_MS, useLinkLanding } = await import("../src/pages/settings/components/linkLandingModel");
const { ModelProviderPicker } = await import("../src/pages/settings/components/ModelProviderPicker");
const { AllConnections } = await import("../src/pages/settings/components/AllConnections");
const { SettingsContext, useStore } = await import("../src/pages/settings/context");
const { renderCard, settle } = await import("../src/pages/settings/testing");
const { UiProvider } = await import("../src/ui/UiProvider");

function WithSettings({ children }: { children: ReactNode }) {
  const store = useStore();
  const history = createMemoryHistory({ initialEntries: ["/settings/integrations"] });
  return (
    <SettingsContext.Provider value={{ store, router: { history } as unknown as AnyRouter }}>
      <QueryClientProvider client={store.queryClient}>
        <UiProvider container={document.body}>{children}</UiProvider>
      </QueryClientProvider>
    </SettingsContext.Provider>
  );
}

function setHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
}

function dispatchVisibility(doc: Document, hidden: boolean) {
  setHidden(doc, hidden);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

const originalScroll = window.HTMLElement.prototype.scrollIntoView;
let root: Root | undefined;
let host: HTMLDivElement | undefined;
let activePage: Awaited<ReturnType<typeof renderCard>> | null = null;

afterEach(async () => {
  dispatchVisibility(document, false);
  setChatDisplay({ "agentPane.display.vscodeMinimap": false });
  activePage?.unmount();
  activePage = null;
  if (root) {
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
  }
  host?.remove();
  host = undefined;
  window.HTMLElement.prototype.scrollIntoView = originalScroll;
});

describe("Wave 78 hidden-tab scroll and layout-read guards", () => {
  test("ChatMinimap defers streaming atLatest scrollHeight read while hidden and syncs on visible return", async () => {
    setChatDisplay({ "agentPane.display.vscodeMinimap": true });
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    const scroller = document.createElement("div");
    document.body.appendChild(scroller);
    let heightReads = 0;
    Object.defineProperty(scroller, "scrollHeight", {
      configurable: true,
      get: () => {
        heightReads += 1;
        return 2000;
      },
    });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => 500 });
    Object.defineProperty(scroller, "scrollTop", { configurable: true, get: () => 1500 });
    const scrollerRef = { current: scroller as HTMLElement | null };
    const layout = {
      tops: Float64Array.from([0]),
      heights: Float64Array.from([400]),
      totalHeight: 2000,
    };

    try {
      await act(async () => {
        root!.render(
          <ChatMinimap
            rows={[{ id: "r1", kind: "assistant", streaming: false } as never]}
            layout={layout as never}
            scroller={scrollerRef}
            viewportHeight={500}
            foot={480}
            width={1400}
            scrolls
          />,
        );
      });

      await act(async () => {
        dispatchVisibility(document, true);
      });
      heightReads = 0;

      // Transitioning into streaming while hidden skips scroller.scrollHeight reads.
      await act(async () => {
        root!.render(
          <ChatMinimap
            rows={[{ id: "r1", kind: "assistant", streaming: true } as never]}
            layout={layout as never}
            scroller={scrollerRef}
            viewportHeight={500}
            foot={480}
            width={1400}
            scrolls
          />,
        );
      });
      expect(heightReads).toBe(0);

      // Returning visible replays the streaming atLatest sync once.
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(heightReads).toBeGreaterThan(0);
    } finally {
      scroller.remove();
    }
  });

  test("useLinkLanding defers initial scrollIntoView while hidden, replays once on visible return, and cleans up on unmount", async () => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    const scrolled: Array<ScrollIntoViewOptions | boolean | undefined> = [];
    window.HTMLElement.prototype.scrollIntoView = function (options) {
      scrolled.push(options);
    };

    function Harness({ target }: { target: string | null }) {
      useLinkLanding(target, true, true);
      return (
        <main className="content">
          <div data-category-page="">
            <section className="section">
              <div data-row-key="appearance.theme">Theme</div>
            </section>
          </div>
        </main>
      );
    }

    await act(async () => {
      dispatchVisibility(document, true);
    });
    jest.useFakeTimers();
    try {
      await act(async () => {
        root!.render(<Harness target='[data-row-key="appearance.theme"]' />);
      });
      expect(scrolled).toEqual([]);

      // Staying hidden longer than LINK_HOLD_MS expires the resize hold without dropping the initial reveal.
      await act(async () => {
        jest.advanceTimersByTime(LINK_HOLD_MS + 1000);
      });
      expect(scrolled).toEqual([]);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolled).toEqual([{ block: "start" }]);
    } finally {
      jest.useRealTimers();
    }

    // Subsequent visibility toggles do not re-scroll.
    await act(async () => {
      dispatchVisibility(document, true);
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual([{ block: "start" }]);

    // Unmounting while hidden cleans up without scrolling on visible return.
    await act(async () => {
      root!.render(<Harness target={null} />);
    });
    await act(async () => {
      dispatchVisibility(document, true);
    });
    await act(async () => {
      root!.render(<Harness target='[data-row-key="appearance.theme"]' />);
    });
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual([{ block: "start" }]);
  });

  test("ModelProviderPicker skips option scrollIntoView on arrow navigation while hidden and scrolls when visible", async () => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    let scrolls = 0;
    window.HTMLElement.prototype.scrollIntoView = () => {
      scrolls += 1;
    };

    function Harness() {
      const trigger = useRef<HTMLButtonElement>(null);
      return (
        <UiProvider container={document.body}>
          <button ref={trigger} type="button">
            Open
          </button>
          <ModelProviderPicker
            open
            setOpen={() => {}}
            trigger={trigger}
            cloud={false}
            disabled={false}
            handingOff={false}
            onPick={() => {}}
          />
        </UiProvider>
      );
    }

    await act(async () => {
      root!.render(<Harness />);
    });

    const input = document.querySelector<HTMLInputElement>("input[role=combobox]")!;
    expect(input).toBeTruthy();

    await act(async () => {
      dispatchVisibility(document, true);
    });
    await act(async () => {
      input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
    });
    expect(scrolls).toBe(0);

    await act(async () => {
      dispatchVisibility(document, false);
    });
    await act(async () => {
      input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
    });
    expect(scrolls).toBe(1);
  });

  test("AllConnections skips tile scrollIntoView and focus while hidden and scrolls/focuses when visible", async () => {
    const scrolled: string[] = [];
    window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      scrolled.push(this.dataset.connectionsEntry ?? "");
    };

    const { mockConnectionsCatalog } = await import("../src/pages/settings/mockConnections");
    const catalog = mockConnectionsCatalog();
    const entries = catalog.ok ? catalog.entries : [];
    const connectedEntry = entries.find((entry) => Boolean(entry.connectionId))!;

    activePage = await renderCard(
      <WithSettings>
        <AllConnections entries={entries} pending={null} busy={false} onRun={async () => {}} />
        <div data-connections-entry={connectedEntry.name}>
          <button type="button" data-tile-control="">
            Configure
          </button>
        </div>
      </WithSettings>,
    );
    await settle();

    const appRow = activePage.container.querySelector<HTMLElement>('[data-all-connections-kind="app"]')!;
    const manageBtn = appRow.querySelector<HTMLButtonElement>("button")!;
    const tileBtn = activePage.container.querySelector<HTMLButtonElement>("[data-tile-control]")!;
    expect(manageBtn).toBeTruthy();

    await act(async () => {
      dispatchVisibility(document, true);
    });
    await act(async () => {
      manageBtn.click();
    });
    expect(scrolled).toEqual([]);
    expect(document.activeElement).not.toBe(tileBtn);

    await act(async () => {
      dispatchVisibility(document, false);
    });
    await act(async () => {
      manageBtn.click();
    });
    expect(scrolled).toEqual([connectedEntry.name]);
    expect(document.activeElement).toBe(tileBtn);
  });
});
