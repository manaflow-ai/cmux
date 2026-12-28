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

const scope = globalThis as Record<string, unknown>;
const DOM_KEYS = [
  "window",
  "document",
  "HTMLElement",
  "Node",
  "Element",
  "Event",
  "CustomEvent",
  "IS_REACT_ACT_ENVIRONMENT",
  "cmuxTheme",
] as const;

function withDom(run: (dom: JSDOM) => Promise<void> | void) {
  return async () => {
    const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
      url: "https://cmux.test/",
    });
    const saved = Object.fromEntries(DOM_KEYS.map((k) => [k, scope[k]]));
    for (const k of DOM_KEYS)
      if (k !== "IS_REACT_ACT_ENVIRONMENT" && k !== "cmuxTheme")
        scope[k] = (dom.window as unknown as Record<string, unknown>)[k];
    scope.window = dom.window;
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    try {
      await run(dom);
    } finally {
      for (const k of DOM_KEYS)
        if (saved[k] === undefined) delete scope[k];
        else scope[k] = saved[k];
      dom.window.close();
    }
  };
}

function fakeMedia(matches = false) {
  const listeners = new Set<() => void>();
  const mql = {
    get matches() {
      return matches;
    },
    media: DARK_SCHEME_QUERY,
    addEventListener: (t: string, fn: () => void) => t === "change" && listeners.add(fn),
    removeEventListener: (t: string, fn: () => void) => t === "change" && listeners.delete(fn),
  } as unknown as MediaQueryList;
  return {
    mql,
    count: () => listeners.size,
    fire(next: boolean) {
      matches = next;
      for (const fn of [...listeners]) fn();
    },
  };
}

describe("Wave 54 — Shared onCmuxThemeChange and onMediaQueryChange hubs", () => {
  test(
    "consolidates 41 subscribers into 1 cmux-theme + 1 media listener and detaches to 0",
    withDom(async (dom) => {
      resetSlotsForTest();
      const win = dom.window as unknown as Window;
      dom.window.document.querySelector("div");
      const media = fakeMedia(false);
      (win as unknown as { matchMedia: () => MediaQueryList }).matchMedia = () => media.mql;

      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      let activeTheme = 0;
      win.addEventListener = ((t: string, fn: EventListenerOrEventListenerObject, o?: unknown) => {
        if (t === CMUX_THEME_EVENT) activeTheme += 1;
        return realAdd(t, fn, o as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((t: string, fn: EventListenerOrEventListenerObject, o?: unknown) => {
        if (t === CMUX_THEME_EVENT) activeTheme -= 1;
        return realRemove(t, fn, o as AddEventListenerOptions);
      }) as typeof win.removeEventListener;

      const slot = defineSlot<Record<string, never>>("chat.thinkingIndicator");
      registerSlotVariant(slot, slot.defaultVariant, () => null);
      registerSlotVariant(slot, "caret", () => null);
      let terminalApplies = 0;
      const stopTerminal = followHostTerminalTheme(() => {
        terminalApplies += 1;
      });
      const stopExtra = onMediaQueryChange(DARK_SCHEME_QUERY, () => {}, win);
      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe({ id }: { id: number }) {
          const s = useSyncExternalStore(subscribeColorScheme, getColorScheme, () => "light");
          return (
            <span data-id={id}>
              {useSlotVariant(slot)}|{useDecoration("updated-card") ?? "none"}|{useShellCardHeaderHeight()}|{s}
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
        expect([activeTheme, media.count(), terminalApplies]).toEqual([1, 1, 1]);

        dom.window.document.documentElement.setAttribute("data-cmux-decoration-updated-card", "confetti");
        const payload = {
          current: {
            colorScheme: "dark",
            slots: { "chat.thinkingIndicator": "caret" },
            variables: { "--cmux-card-header-height": "36px" },
          },
        };
        (win as unknown as { cmuxTheme?: unknown }).cmuxTheme = payload;
        scope.cmuxTheme = payload;
        await act(async () => {
          win.dispatchEvent(new dom.window.CustomEvent(CMUX_THEME_EVENT));
        });
        expect(terminalApplies).toBe(2);
        expect(host.querySelector("[data-id='9']")?.textContent).toBe("caret|confetti|36|dark");

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        stopTerminal();
        stopExtra();
        expect([activeTheme, media.count()]).toEqual([0, 0]);
      } finally {
        if (root)
          await act(async () => {
            root!.unmount();
          });
        stopTerminal();
        stopExtra();
        resetSlotsForTest();
      }
    }),
  );

  test(
    "preserves duplicate-callback identity and isolates throwing listeners",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const media = fakeMedia(false);
      (win as unknown as { matchMedia: () => MediaQueryList }).matchMedia = () => media.mql;
      const origError = console.error;
      console.error = () => {};
      try {
        let tCalls = 0,
          tAfter = 0,
          mCalls = 0,
          mAfter = 0;
        const tShared = () => {
          tCalls += 1;
        };
        const mShared = () => {
          mCalls += 1;
        };
        const stops = [
          onCmuxThemeChange(tShared, win),
          onCmuxThemeChange(tShared, win),
          onCmuxThemeChange(() => {
            throw new Error("boom");
          }, win),
          onCmuxThemeChange(() => {
            tAfter += 1;
          }, win),
          onMediaQueryChange(DARK_SCHEME_QUERY, mShared, win),
          onMediaQueryChange(DARK_SCHEME_QUERY, mShared, win),
          onMediaQueryChange(
            DARK_SCHEME_QUERY,
            () => {
              throw new Error("boom");
            },
            win,
          ),
          onMediaQueryChange(
            DARK_SCHEME_QUERY,
            () => {
              mAfter += 1;
            },
            win,
          ),
        ];
        stops[0]!();
        stops[0]!();
        stops[4]!();
        stops[4]!();
        win.dispatchEvent(new dom.window.CustomEvent(CMUX_THEME_EVENT));
        media.fire(true);
        expect([tCalls, tAfter, mCalls, mAfter]).toEqual([1, 1, 1, 1]);
        for (const stop of stops) stop();
        expect(media.count()).toBe(0);
      } finally {
        console.error = origError;
      }
    }),
  );
});
