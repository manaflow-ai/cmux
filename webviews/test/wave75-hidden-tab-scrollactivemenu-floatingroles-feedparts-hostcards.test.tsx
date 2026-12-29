// l10n-allow-file: test fixtures.
import { afterAll, afterEach, describe, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../src/pages/settings/testDom";

const restore = installDom();
afterAll(() => restore());

const { scrollActiveMenuRow } = await import("../src/agent-session/acpmux/scrollActiveMenuRow");
const { FloatingRoles } = await import("../src/ui/FloatingRoles");
const { FeedRow } = await import("../src/pages/feed/parts");
const { createStrings } = await import("../src/pages/shared/i18n");
const { default: feedStrings } = await import("../src/pages/feed/generated/strings.json");
const { renderCard, settle } = await import("../src/pages/settings/testing");
const { Backdrops } = await import("../src/pages/settings/components/HostCards");

let root: Root | undefined;
let host: HTMLDivElement | undefined;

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

afterEach(async () => {
  setHidden(document, false);
  if (root) {
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
  }
  host?.remove();
  host = undefined;
});

describe("Wave 75 hidden-tab deferred scroll/measure/preview guards", () => {
  test("scrollActiveMenuRow defers while hidden, replays only latest active row on visible return, and skips detached menus", () => {
    const menu = document.createElement("div");
    const rowA = document.createElement("div");
    rowA.id = "menu-row-a";
    const rowB = document.createElement("div");
    rowB.id = "menu-row-b";
    menu.append(rowA, rowB);
    document.body.appendChild(menu);

    const scrolled: string[] = [];
    rowA.scrollIntoView = () => scrolled.push("a");
    rowB.scrollIntoView = () => scrolled.push("b");

    setHidden(document, true);
    scrollActiveMenuRow(menu, rowA.id);
    scrollActiveMenuRow(menu, rowB.id);
    expect(scrolled).toEqual([]);

    dispatchVisibility(document, false);
    expect(scrolled).toEqual(["b"]);

    // Subsequent visibility toggles do not re-scroll once replayed.
    dispatchVisibility(document, true);
    dispatchVisibility(document, false);
    expect(scrolled).toEqual(["b"]);

    // Returned cleanup cancels a pending hidden scroll so closed menus release listeners immediately.
    setHidden(document, true);
    const stopPending = scrollActiveMenuRow(menu, rowA.id);
    expect(typeof stopPending).toBe("function");
    stopPending?.();
    dispatchVisibility(document, false);
    expect(scrolled).toEqual(["b"]);

    // Detached menu does not scroll on visible return.
    setHidden(document, true);
    scrollActiveMenuRow(menu, rowA.id);
    menu.remove();
    dispatchVisibility(document, false);
    expect(scrolled).toEqual(["b"]);
  });

  test("FloatingRoles defers initial measurement and 300ms follow-up timer while hidden, then measures on visible return", async () => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    let rectReads = 0;
    const origRect = window.HTMLElement.prototype.getBoundingClientRect;
    window.HTMLElement.prototype.getBoundingClientRect = function () {
      rectReads += 1;
      return {
        top: 0,
        bottom: 36,
        left: 0,
        right: 120,
        width: 120,
        height: 36,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    jest.useFakeTimers();
    try {
      setHidden(document, true);
      await act(async () => {
        root!.render(<FloatingRoles />);
      });
      expect(rectReads).toBe(0);
      expect(host.querySelector("[data-floating-roles-measured]")?.getAttribute("data-floating-roles-measured")).toBe(
        "0",
      );

      // Advancing past 300ms while hidden performs no reads.
      await act(async () => {
        jest.advanceTimersByTime(500);
      });
      expect(rectReads).toBe(0);

      // Becoming visible measures immediately and schedules the 300ms follow-up.
      await act(async () => {
        dispatchVisibility(document, false);
      });
      const afterShowReads = rectReads;
      expect(afterShowReads).toBeGreaterThan(0);
      expect(host.querySelector("[data-floating-roles-measured]")?.getAttribute("data-floating-roles-measured")).toBe(
        "5",
      );

      // Hiding before 300ms cancels the follow-up timer so it never fires while hidden.
      await act(async () => {
        dispatchVisibility(document, true);
        jest.advanceTimersByTime(500);
      });
      expect(rectReads).toBe(afterShowReads);

      // Returning visible completes the follow-up cleanly.
      await act(async () => {
        dispatchVisibility(document, false);
        jest.advanceTimersByTime(350);
      });
      expect(rectReads).toBeGreaterThan(afterShowReads);
    } finally {
      jest.useRealTimers();
      window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("FeedRow revealOnSelect defers scrollIntoView while hidden, replays on visible return, and cleans up on deselect", async () => {
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);

    const strings = createStrings(feedStrings, ["en"]);
    const makeLine = (selected: boolean) =>
      ({
        type: "row",
        id: "item-1",
        selected,
        pending: false,
        threadCount: 1,
        entry: {
          item: {
            id: "item-1",
            kind: "agent_completed",
            created_at: 1_700_000_000_000,
            read_at: null,
            row: {
              headline: "Finished task",
              who: "Claude",
              where: "cmux",
              detail: "",
              detail_is_code: false,
              local: true,
            },
          },
        },
      }) as unknown as Parameters<typeof FeedRow>[0]["line"];

    let scrolls = 0;
    const origScroll = window.HTMLElement.prototype.scrollIntoView;
    window.HTMLElement.prototype.scrollIntoView = () => {
      scrolls += 1;
    };

    try {
      setHidden(document, true);
      await act(async () => {
        root!.render(
          <FeedRow line={makeLine(true)} strings={strings} time="1m" onSelect={() => {}} onOpen={() => {}} />,
        );
      });
      expect(scrolls).toBe(0);

      // Deselecting while still hidden cleans up the deferred listener so showing does not scroll.
      await act(async () => {
        root!.render(
          <FeedRow line={makeLine(false)} strings={strings} time="1m" onSelect={() => {}} onOpen={() => {}} />,
        );
      });
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toBe(0);

      // Selecting while hidden and then returning visible replays scrollIntoView once.
      setHidden(document, true);
      await act(async () => {
        root!.render(
          <FeedRow line={makeLine(true)} strings={strings} time="1m" onSelect={() => {}} onOpen={() => {}} />,
        );
      });
      expect(scrolls).toBe(0);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toBe(1);
    } finally {
      window.HTMLElement.prototype.scrollIntoView = origScroll;
    }
  });

  test("HostCards Backdrops defers revealTile while hidden and cancels preview dwell / ends preview on hide", async () => {
    let scrolls = 0;
    const origScroll = window.HTMLElement.prototype.scrollIntoView;
    window.HTMLElement.prototype.scrollIntoView = () => {
      scrolls += 1;
    };

    try {
      setHidden(document, true);
      const page = await renderCard(<Backdrops focus="appearance.background" workspace={null} />, {
        mock: { values: { "appearance.background": "starryNight" } },
      });
      expect(scrolls).toBe(0);
      expect(document.activeElement?.getAttribute("aria-label")).not.toBe("The Starry Night");

      // Returning visible replays revealTile once (scrollIntoView + focus).
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolls).toBe(1);
      expect(document.activeElement?.getAttribute("aria-label")).toBe("The Starry Night");

      // Hover dwell starts a preview; hiding mid-dwell cancels it without invoking preview.
      const tile = page.container.querySelector<HTMLButtonElement>('[aria-label="The Starry Night"]')!;
      const previewOps = () => page.provider.log.filter((entry) => entry.op === "cmux.settings.preview");
      const previewEndOps = () => page.provider.log.filter((entry) => entry.op === "cmux.settings.preview.end");

      jest.useFakeTimers();
      try {
        await act(async () => {
          tile.dispatchEvent(new window.MouseEvent("pointerover", { bubbles: true }));
          dispatchVisibility(document, true);
          jest.advanceTimersByTime(500);
        });
        expect(previewOps().length).toBe(0);

        // When visible, dwell starts preview; hiding ends the active preview cleanly.
        await act(async () => {
          dispatchVisibility(document, false);
          tile.dispatchEvent(new window.MouseEvent("pointerover", { bubbles: true }));
          jest.advanceTimersByTime(300);
        });
        expect(previewOps().length).toBe(1);
        const endsBeforeHide = previewEndOps().length;
        await act(async () => {
          dispatchVisibility(document, true);
        });
        expect(previewEndOps().length).toBeGreaterThan(endsBeforeHide);
      } finally {
        jest.useRealTimers();
      }
      await settle();
      page.unmount();
    } finally {
      window.HTMLElement.prototype.scrollIntoView = origScroll;
    }
  });
});
