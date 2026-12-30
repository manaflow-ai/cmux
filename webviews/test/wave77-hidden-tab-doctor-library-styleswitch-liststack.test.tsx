// l10n-allow-file: test fixtures.
import { QueryClientProvider } from "@tanstack/react-query";
import { createMemoryHistory, type AnyRouter } from "@tanstack/react-router";
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act, useState, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../src/pages/settings/testDom";
import { installVirtualSizes } from "./support/virtualSizes";
import { installCardRects, settingsCardSizes } from "./support/settingsCardSizes";

const restore = installDom();
afterAll(() => restore());
installVirtualSizes({ HTMLElement: globalThis.window.HTMLElement }, settingsCardSizes);
installCardRects({ HTMLElement: globalThis.window.HTMLElement });

const { renderCard, settle } = await import("../src/pages/settings/testing");
const { SettingsContext, useStore } = await import("../src/pages/settings/context");
const { CustomizeDoctorCard } = await import("../src/pages/settings/components/CustomizeDoctorCard");
const { CustomizeLibraryCard } = await import("../src/pages/settings/components/CustomizeLibraryCard");
const { mockDoctor } = await import("../src/pages/settings/mockDoctor");
const { DOCTOR_FOCUS } = await import("../src/pages/settings/customizeDoctor");
const { StyleSwitch } = await import("../src/agent-session/acpmux/newtab/StyleSwitch");
const { useTrayToggle } = await import("../src/agent-session/acpmux/list/useListStack");

function WithProviders({ children }: { children: ReactNode }) {
  const store = useStore();
  const history = createMemoryHistory({ initialEntries: ["/settings/personalization"] });
  return (
    <SettingsContext.Provider value={{ store, router: { history } as unknown as AnyRouter }}>
      <QueryClientProvider client={store.queryClient}>
        <main className="content">{children}</main>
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
let activePage: Awaited<ReturnType<typeof renderCard>> | null = null;
let root: Root | undefined;
let host: HTMLDivElement | undefined;

afterEach(async () => {
  setHidden(document, false);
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

describe("Wave 77 hidden-tab deferred reveals and measurements", () => {
  test("CustomizeDoctorCard defers card reveal while hidden, replays once on visible return, and cleans up on unmount", async () => {
    const scrolled: string[] = [];
    window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      scrolled.push(this.dataset.card ?? "");
    };

    setHidden(document, true);
    activePage = await renderCard(
      <WithProviders>
        <CustomizeDoctorCard focus={DOCTOR_FOCUS} />
      </WithProviders>,
      { mock: { doctor: mockDoctor() } },
    );
    await settle();
    expect(scrolled).toEqual([]);

    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual(["customizeDoctor"]);

    // Repeated visibility toggles do not re-scroll.
    await act(async () => {
      dispatchVisibility(document, true);
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual(["customizeDoctor"]);

    activePage.unmount();
    activePage = null;

    // Unmounting while hidden cleans up listener.
    setHidden(document, true);
    activePage = await renderCard(
      <WithProviders>
        <CustomizeDoctorCard focus={DOCTOR_FOCUS} />
      </WithProviders>,
      { mock: { doctor: mockDoctor() } },
    );
    await settle();
    activePage.unmount();
    activePage = null;
    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual(["customizeDoctor"]);
  });

  test("CustomizeLibraryCard defers card reveal while hidden, replays once on visible return, and cleans up on unmount", async () => {
    const scrolled: string[] = [];
    window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      scrolled.push(this.dataset.card ?? "");
    };

    setHidden(document, true);
    activePage = await renderCard(
      <WithProviders>
        <CustomizeLibraryCard reveal />
      </WithProviders>,
    );
    await settle();
    expect(scrolled).toEqual([]);

    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual(["customizeLibrary"]);

    // Repeated visibility toggles do not re-scroll.
    await act(async () => {
      dispatchVisibility(document, true);
      dispatchVisibility(document, false);
    });
    expect(scrolled).toEqual(["customizeLibrary"]);
  });

  test("StyleSwitch defers label offset measurement while hidden and places label on visible return", async () => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    await act(async () => {
      root!.render(<StyleSwitch current="minimal" onPick={() => {}} onCancel={() => {}} />);
    });

    const dots = host.querySelectorAll<HTMLElement>(".nt-style-option");
    expect(dots.length).toBeGreaterThan(1);
    const secondDot = dots[1]!;
    let offsetReads = 0;
    Object.defineProperty(secondDot, "offsetLeft", {
      configurable: true,
      get: () => {
        offsetReads += 1;
        return 40;
      },
    });
    Object.defineProperty(secondDot, "offsetWidth", {
      configurable: true,
      get: () => {
        offsetReads += 1;
        return 20;
      },
    });

    const label = host.querySelector<HTMLElement>(".nt-style-name")!;
    const secondInput = secondDot.querySelector<HTMLInputElement>("input")!;
    await act(async () => {
      dispatchVisibility(document, true);
    });
    await act(async () => {
      secondInput.dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }));
    });
    expect(offsetReads).toBe(0);
    expect(label.style.left).toBe("");

    await act(async () => {
      dispatchVisibility(document, false);
    });
    expect(offsetReads).toBe(2);
    expect(label.style.left).toBe("50px");
  });

  test("useTrayToggle skips hidden clicks, pauses rAF on hide without releasing early, and resumes height check on visible return", async () => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    const toggledCalls: boolean[] = [];
    const engine = { trayToggled: (on: boolean) => toggledCalls.push(on) };

    const frames = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    const origRaf = globalThis.requestAnimationFrame;
    const origCancel = globalThis.cancelAnimationFrame;
    globalThis.requestAnimationFrame = (cb) => {
      const id = ++nextId;
      frames.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      frames.delete(id);
    };
    const flushOneFrame = () => {
      const pending = [...frames.values()];
      frames.clear();
      for (const cb of pending) cb(0);
    };

    function Harness() {
      const [dock, setDock] = useState<HTMLDivElement | null>(null);
      useTrayToggle(dock, engine);
      return (
        <div ref={setDock}>
          <div className="acpmux-running-tray">
            <button type="button" aria-expanded="false">
              Toggle
            </button>
          </div>
        </div>
      );
    }

    try {
      await act(async () => {
        root!.render(<Harness />);
      });
      const tray = host.querySelector<HTMLElement>(".acpmux-running-tray")!;
      const btn = host.querySelector<HTMLButtonElement>("button")!;
      let rectReads = 0;
      let trayHeight = 32;
      tray.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          top: 0,
          bottom: trayHeight,
          left: 0,
          right: 200,
          width: 200,
          height: trayHeight,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      };

      // Hidden click does nothing (no rect read, no trayToggled, no rAF).
      dispatchVisibility(document, true);
      btn.click();
      expect(rectReads).toBe(0);
      expect(toggledCalls).toEqual([]);
      expect(frames.size).toBe(0);

      // Visible click holds trayToggled(true); hiding cancels rAF WITHOUT releasing early.
      dispatchVisibility(document, false);
      btn.click();
      expect(rectReads).toBe(1);
      expect(toggledCalls).toEqual([true]);
      expect(frames.size).toBe(1);

      dispatchVisibility(document, true);
      expect(frames.size).toBe(0);
      expect(toggledCalls).toEqual([true]);

      // Tray expanded while hidden: returning visible measures new height and keeps trayToggled(true).
      trayHeight = 96;
      dispatchVisibility(document, false);
      expect(frames.size).toBe(1);
      flushOneFrame();
      flushOneFrame();
      expect(toggledCalls).toEqual([true]);

      // Click with unchanged height across hide/show releases trayToggled(false) after visible 2-frame check.
      btn.click();
      expect(toggledCalls).toEqual([true, true]);
      dispatchVisibility(document, true);
      expect(frames.size).toBe(0);
      expect(toggledCalls).toEqual([true, true]);
      dispatchVisibility(document, false);
      flushOneFrame();
      flushOneFrame();
      expect(toggledCalls).toEqual([true, true, false]);
    } finally {
      globalThis.requestAnimationFrame = origRaf;
      globalThis.cancelAnimationFrame = origCancel;
    }
  });
});
