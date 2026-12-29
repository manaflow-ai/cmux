import { afterAll, afterEach, describe, expect, mock, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../src/pages/settings/testDom";
import { LINES_KEY } from "../src/pages/settings/rowLayout";

const restoreDom = installDom();
afterAll(() => restoreDom());

const { renderPage, rowElement, ops } = await import("../src/pages/settings/testing");
const { scrollRangeIn, scrollRangeInBoxes, findMatchOffset } =
  await import("../src/agent-session/acpmux/transcript/findReveal");
const { FIND_ACTIVE_HIGHLIGHT } = await import("../src/agent-session/acpmux/conversation/chatFind");
const { HelpSheet } = await import("../src/agent-session/acpmux/HelpSheet");
const { ComposerCustomizer } = await import("../src/agent-session/acpmux/ComposerCustomizer");
const { setExperimentSwitches } = await import("../src/experiments/switches");

const setPageHidden = (hidden: boolean) => {
  if (hidden) {
    document.documentElement.setAttribute("data-cmux-page-hidden", "1");
  } else {
    document.documentElement.removeAttribute("data-cmux-page-hidden");
  }
};

const flushMutations = async () => {
  await act(async () => {
    await Promise.resolve();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
};

describe("Wave 64 hidden-tab guards", () => {
  let roots: Root[] = [];
  let hosts: HTMLElement[] = [];

  const mount = () => {
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    hosts.push(host);
    roots.push(root);
    return { host, root };
  };

  afterEach(async () => {
    setPageHidden(false);
    for (const root of roots) {
      await act(async () => {
        root.unmount();
      });
    }
    for (const host of hosts) host.remove();
    roots = [];
    hosts = [];
    setExperimentSwitches({});
  });

  test("findReveal skips layout reads and scroll writes while page is hidden", () => {
    const scroller = document.createElement("div");
    const inner = document.createElement("div");
    const text = document.createTextNode("match target");
    inner.appendChild(text);
    scroller.appendChild(inner);
    document.body.appendChild(scroller);

    let scrollerReads = 0;
    let rangeReads = 0;
    Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 300 });
    Object.defineProperty(inner, "scrollHeight", { configurable: true, value: 600 });
    Object.defineProperty(inner, "clientHeight", { configurable: true, value: 150 });
    inner.style.overflowY = "auto";
    scroller.scrollTop = 100;

    scroller.getBoundingClientRect = () => {
      scrollerReads += 1;
      return {
        left: 0,
        top: 0,
        right: 500,
        bottom: 300,
        width: 500,
        height: 300,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    inner.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 0,
        right: 500,
        bottom: 150,
        width: 500,
        height: 150,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;

    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, 5);
    range.getBoundingClientRect = () => {
      rangeReads += 1;
      return {
        left: 0,
        top: 420,
        right: 80,
        bottom: 440,
        width: 80,
        height: 20,
        x: 0,
        y: 420,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const prevCss = (globalThis as { CSS?: unknown }).CSS;
    const highlights = new Map<string, Set<Range>>([[FIND_ACTIVE_HIGHLIGHT, new Set([range])]]);
    (globalThis as { CSS?: unknown }).CSS = { highlights };
    const by = mock((_delta: number) => {});

    try {
      setPageHidden(true);
      scrollRangeIn(scroller, range, 0, 0, by);
      scrollRangeInBoxes(scroller, range);
      expect(findMatchOffset(scroller)).toBeUndefined();
      expect(scrollerReads).toBe(0);
      expect(rangeReads).toBe(0);
      expect(by).not.toHaveBeenCalled();

      setPageHidden(false);
      scrollRangeIn(scroller, range, 0, 0, by);
      expect(findMatchOffset(scroller)).toBe(520);
      expect(scrollerReads).toBeGreaterThan(0);
      expect(rangeReads).toBeGreaterThan(0);
      expect(by).toHaveBeenCalledTimes(1);
    } finally {
      (globalThis as { CSS?: unknown }).CSS = prevCss;
      scroller.remove();
    }
  });

  test("HelpSheet defers search focus until visible and skips hidden scroller layout reads", async () => {
    const other = document.createElement("button");
    document.body.appendChild(other);
    other.focus();

    try {
      setPageHidden(true);
      const { host, root } = mount();
      await act(async () => {
        root.render(<HelpSheet commands={[]} onInsert={() => {}} onClose={() => {}} />);
      });
      await flushMutations();

      const input = host.querySelector<HTMLInputElement>("input.acpmux-help-search")!;
      const list = host.querySelector<HTMLDivElement>("#acpmux-help-list")!;
      expect(input).not.toBeNull();
      expect(list).not.toBeNull();
      expect(document.activeElement).toBe(other);

      let listReads = 0;
      list.getBoundingClientRect = () => {
        listReads += 1;
        return {
          left: 0,
          top: 0,
          right: 300,
          bottom: 200,
          width: 300,
          height: 200,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      };

      await act(async () => {
        list.dispatchEvent(
          new window.MouseEvent("mousedown", { bubbles: true, cancelable: true, clientX: 50, clientY: 50 }),
        );
      });
      expect(listReads).toBe(0);

      setPageHidden(false);
      await flushMutations();
      expect(document.activeElement).toBe(input);

      await act(async () => {
        list.dispatchEvent(
          new window.MouseEvent("mousedown", { bubbles: true, cancelable: true, clientX: 50, clientY: 50 }),
        );
      });
      expect(listReads).toBe(1);
    } finally {
      other.remove();
    }
  });

  test("ComposerCustomizer skips hidden click layout read and native menu open", async () => {
    setExperimentSwitches({ composerCustomizer: true });
    const postMessage = mock((_payload: unknown) => {});
    const prevWebkit = (window as unknown as { webkit?: unknown }).webkit;
    (window as unknown as { webkit?: unknown }).webkit = {
      messageHandlers: { agentSession: { postMessage } },
    };

    try {
      const { host, root } = mount();
      await act(async () => {
        root.render(<ComposerCustomizer />);
      });
      const button = host.querySelector<HTMLButtonElement>("button.acpmux-composer-customize")!;
      expect(button).not.toBeNull();

      let reads = 0;
      button.getBoundingClientRect = () => {
        reads += 1;
        return {
          left: 100,
          top: 200,
          right: 180,
          bottom: 224,
          width: 80,
          height: 24,
          x: 100,
          y: 200,
          toJSON: () => ({}),
        } as DOMRect;
      };

      setPageHidden(true);
      await act(async () => {
        button.click();
      });
      expect(reads).toBe(0);
      expect(postMessage).not.toHaveBeenCalled();

      setPageHidden(false);
      await act(async () => {
        button.click();
      });
      expect(reads).toBe(1);
      expect(postMessage).toHaveBeenCalled();
    } finally {
      (window as unknown as { webkit?: unknown }).webkit = prevWebkit;
    }
  });

  test("RowLayoutEditor skips hidden pointerdown layout reads and cancels active drag on hide", async () => {
    const page = await renderPage({
      path: `/settings/sidebar?focus=${LINES_KEY}`,
      mock: { values: { [LINES_KEY]: [["icon", "name", "branch"], ["agentStatus"]] } },
    });
    try {
      const editor = rowElement(page.container, LINES_KEY).querySelector<HTMLElement>("[data-row-layout-editor]")!;
      const line0 = editor.querySelector<HTMLElement>('[data-layout-line="0"]')!;
      const chip = editor.querySelector<HTMLElement>(
        '[data-layout-line="0"] [data-chip="branch"] .row-layout-chip-grab',
      )!;
      expect(chip).not.toBeNull();

      let lineReads = 0;
      line0.getBoundingClientRect = () => {
        lineReads += 1;
        return {
          left: 0,
          top: 0,
          right: 400,
          bottom: 36,
          width: 400,
          height: 36,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      };

      const PE = (window as unknown as { PointerEvent?: typeof PointerEvent }).PointerEvent ?? window.MouseEvent;

      // Hidden pointerdown + move must not measure or start a drag.
      setPageHidden(true);
      await flushMutations();
      await act(async () => {
        chip.dispatchEvent(new PE("pointerdown", { bubbles: true, button: 0, clientX: 20, clientY: 18 }));
        chip.dispatchEvent(new PE("pointermove", { bubbles: true, button: 0, clientX: 90, clientY: 60 }));
      });
      expect(lineReads).toBe(0);

      // Start drag while visible, hide mid-drag, then release -> drag cancelled without committing.
      setPageHidden(false);
      await flushMutations();
      const beforeSets = ops(page.provider, "cmux.settings.set").length;
      await act(async () => {
        chip.dispatchEvent(new PE("pointerdown", { bubbles: true, button: 0, clientX: 20, clientY: 18 }));
        chip.dispatchEvent(new PE("pointermove", { bubbles: true, button: 0, clientX: 90, clientY: 60 }));
      });
      expect(lineReads).toBeGreaterThan(0);

      setPageHidden(true);
      await flushMutations();
      await act(async () => {
        chip.dispatchEvent(new PE("pointerup", { bubbles: true, button: 0, clientX: 90, clientY: 60 }));
      });
      expect(ops(page.provider, "cmux.settings.set").length).toBe(beforeSets);
    } finally {
      page.unmount();
    }
  });
});
