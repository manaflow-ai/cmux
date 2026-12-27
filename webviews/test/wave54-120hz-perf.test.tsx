import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useSyncExternalStore } from "react";
import { createRoot, type Root } from "react-dom/client";
import { followHostTerminalTheme } from "../src/appearance";
import { useShellCardHeaderHeight } from "../src/agent-session/acpmux/header/shellCard";
import { getColorScheme, subscribeColorScheme } from "../src/pages/changelog/colorScheme";
import { defineSlot, registerSlotVariant, resetSlotsForTest, useSlotVariant } from "../src/slots/registry";
import { useDecoration } from "../src/theme/decorations";
import { DARK_SCHEME_QUERY, onMediaQueryChange } from "../src/ui/mediaQuery";
import { CMUX_THEME_EVENT, onCmuxThemeChange } from "../src/ui/themeEvent";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

function withDom(run: (dom: JSDOM) => Promise<void> | void) {
  return async () => {
    const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
      url: "https://cmux.test/",
    });
    const saved = {
      window: scope.window,
      document: scope.document,
      HTMLElement: scope.HTMLElement,
      Node: scope.Node,
      Element: scope.Element,
      Event: scope.Event,
      CustomEvent: scope.CustomEvent,
      IS_REACT_ACT_ENVIRONMENT: scope.IS_REACT_ACT_ENVIRONMENT,
      cmuxTheme: scope.cmuxTheme,
    };
    scope.window = dom.window;
    scope.document = dom.window.document;
    scope.HTMLElement = dom.window.HTMLElement;
    scope.Node = dom.window.Node;
    scope.Element = dom.window.Element;
    scope.Event = dom.window.Event;
    scope.CustomEvent = dom.window.CustomEvent;
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    try {
      await run(dom);
    } finally {
      for (const [key, value] of Object.entries(saved)) {
        if (value === undefined) delete scope[key];
        else scope[key] = value;
      }
      dom.window.close();
    }
  };
}

function fakeMediaQuery(initialMatches = false) {
  const listeners = new Set<() => void>();
  let matches = initialMatches;
  const mql = {
    get matches() {
      return matches;
    },
    media: DARK_SCHEME_QUERY,
    onchange: null,
    addEventListener(type: string, fn: () => void) {
      if (type === "change") listeners.add(fn);
    },
    removeEventListener(type: string, fn: () => void) {
      if (type === "change") listeners.delete(fn);
    },
    addListener() {},
    removeListener() {},
    dispatchEvent() {
      return true;
    },
  } as unknown as MediaQueryList;
  return {
    mql,
    listenerCount: () => listeners.size,
    fire(next: boolean) {
      matches = next;
      for (const fn of Array.from(listeners)) fn();
    },
  };
}

describe("Wave 54 — Shared onCmuxThemeChange and onMediaQueryChange event hubs", () => {
  test(
    "consolidates N subscribers across Slot, useDecoration, useShellCardHeaderHeight, colorScheme, and followHostTerminalTheme into 1 cmux-theme + 1 media listener and detaches cleanly",
    withDom(async (dom) => {
      resetSlotsForTest();
      const win = dom.window as unknown as Window;
      // Warm JSDOM's lazy DOMSelector before spying on addEventListener.
      dom.window.document.querySelector("div");
      const darkMedia = fakeMediaQuery(false);
      (win as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = () => darkMedia.mql;

      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      let activeThemeListeners = 0;
      let totalThemeAdds = 0;
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === CMUX_THEME_EVENT) {
          activeThemeListeners += 1;
          totalThemeAdds += 1;
        }
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === CMUX_THEME_EVENT) activeThemeListeners -= 1;
        return realRemove(type, listener, options as AddEventListenerOptions);
      }) as typeof win.removeEventListener;

      const slot = defineSlot<Record<string, never>>("chat.thinkingIndicator");
      registerSlotVariant(slot, slot.defaultVariant, () => null);
      registerSlotVariant(slot, "caret", () => null);

      let terminalApplies = 0;
      const stopTerminal = followHostTerminalTheme(() => {
        terminalApplies += 1;
      });
      const stopExtraMedia = onMediaQueryChange(DARK_SCHEME_QUERY, () => {}, win);

      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe({ id }: { id: number }) {
          const variant = useSlotVariant(slot);
          const deco = useDecoration("updated-card");
          const cardHeight = useShellCardHeaderHeight();
          const scheme = useSyncExternalStore(subscribeColorScheme, getColorScheme, () => "light");
          return (
            <span data-id={id}>
              {variant}|{deco ?? "none"}|{cardHeight}|{scheme}
            </span>
          );
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(
            <div>
              {Array.from({ length: 10 }, (_, i) => (
                <Probe key={i} id={i} />
              ))}
            </div>,
          );
        });

        // 10 Slots + 10 useDecoration + 10 useShellCardHeaderHeight + 10 colorScheme + followHostTerminalTheme = 41 subscribers -> 1 window listener!
        expect(activeThemeListeners).toBe(1);
        expect(totalThemeAdds).toBe(1);
        // 10 colorScheme + extra media listener = 11 subscribers -> 1 MediaQueryList listener!
        expect(darkMedia.listenerCount()).toBe(1);
        expect(terminalApplies).toBe(1);
        expect(host.querySelector("[data-id='0']")?.textContent).toBe(`${slot.defaultVariant}|none|0|light`);

        // Push a host theme update and verify every consumer updates through the single shared listener.
        dom.window.document.documentElement.setAttribute("data-cmux-decoration-updated-card", "confetti");
        const themePayload = {
          current: {
            colorScheme: "dark",
            slots: { "chat.thinkingIndicator": "caret" },
            variables: { "--cmux-card-header-height": "36px" },
          },
        };
        (win as unknown as { cmuxTheme?: unknown }).cmuxTheme = themePayload;
        scope.cmuxTheme = themePayload;
        await act(async () => {
          win.dispatchEvent(new dom.window.CustomEvent(CMUX_THEME_EVENT));
        });
        expect(terminalApplies).toBe(2);
        expect(host.querySelector("[data-id='9']")?.textContent).toBe("caret|confetti|36|dark");

        // Unmount all React consumers and unsubscribe manual listeners -> 0 active listeners.
        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        stopTerminal();
        stopExtraMedia();
        expect(activeThemeListeners).toBe(0);
        expect(darkMedia.listenerCount()).toBe(0);
      } finally {
        if (root) {
          await act(async () => {
            root!.unmount();
          });
          await settleReact();
        }
        stopTerminal();
        stopExtraMedia();
        resetSlotsForTest();
      }
    }),
  );

  test(
    "preserves duplicate-callback subscription identity and isolates throwing listeners",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const darkMedia = fakeMediaQuery(false);
      (win as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = () => darkMedia.mql;

      const origError = console.error;
      console.error = () => {};
      try {
        // Duplicate callback identity on onCmuxThemeChange
        let themeCalls = 0;
        const sharedThemeFn = () => {
          themeCalls += 1;
        };
        const stopThemeA = onCmuxThemeChange(sharedThemeFn, win);
        const stopThemeB = onCmuxThemeChange(sharedThemeFn, win);
        const stopThrowingTheme = onCmuxThemeChange(() => {
          throw new Error("boom-theme");
        }, win);
        let afterThemeThrow = 0;
        const stopAfterTheme = onCmuxThemeChange(() => {
          afterThemeThrow += 1;
        }, win);

        stopThemeA();
        stopThemeA(); // idempotent
        win.dispatchEvent(new dom.window.CustomEvent(CMUX_THEME_EVENT));
        expect(themeCalls).toBe(1);
        expect(afterThemeThrow).toBe(1);
        stopThemeB();
        stopThrowingTheme();
        stopAfterTheme();

        // Duplicate callback identity & error isolation on onMediaQueryChange
        let mediaCalls = 0;
        const sharedMediaFn = () => {
          mediaCalls += 1;
        };
        const stopMediaA = onMediaQueryChange(DARK_SCHEME_QUERY, sharedMediaFn, win);
        const stopMediaB = onMediaQueryChange(DARK_SCHEME_QUERY, sharedMediaFn, win);
        const stopThrowingMedia = onMediaQueryChange(
          DARK_SCHEME_QUERY,
          () => {
            throw new Error("boom-media");
          },
          win,
        );
        let afterMediaThrow = 0;
        const stopAfterMedia = onMediaQueryChange(
          DARK_SCHEME_QUERY,
          () => {
            afterMediaThrow += 1;
          },
          win,
        );

        stopMediaA();
        stopMediaA(); // idempotent
        darkMedia.fire(true);
        expect(mediaCalls).toBe(1);
        expect(afterMediaThrow).toBe(1);
        stopMediaB();
        stopThrowingMedia();
        stopAfterMedia();
        expect(darkMedia.listenerCount()).toBe(0);
      } finally {
        console.error = origError;
      }
    }),
  );
});
