// l10n-allow-file: test fixture titles and URLs, not shipped UI.
import { afterAll, afterEach, beforeAll, expect, jest, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/", pretendToBeVisual: true });
const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "localStorage",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

beforeAll(() => {
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle,
    localStorage: dom.window.localStorage,
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
});

afterEach(async () => {
  const { resetHoverCardGroupForTests } = await import("../src/ui/hoverIntent");
  const { resetPointerRestForTests } = await import("../src/ui/scrollHover");
  resetHoverCardGroupForTests();
  resetPointerRestForTests();
  jest.useRealTimers();
});

afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

const PR_A = "https://github.com/manaflow-ai/cmux/pull/84001";
const PR_B = "https://github.com/manaflow-ai/cmux/pull/84002";

async function mountTwoGitHubLinks() {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { UrlChip } = await import("../src/agent-session/acpmux/chips/LinkChips");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  const { resetLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  const { resetPullRequestStore } = await import("../src/agent-session/acpmux/chips/pullRequestStore");

  resetLinkStore();
  resetPullRequestStore();
  setChipHost(async (method, params) => {
    if (method !== "pr.inspect") return undefined;
    const url = String(params.url ?? "");
    const number = url.endsWith("84001") ? 84001 : 84002;
    return {
      pullRequest: {
        url,
        number,
        title: `PR #${number} title`,
        state: "open",
        author: "reviewer",
      },
      fetchedAt: Date.now() / 1000,
      reading: false,
    };
  });

  const rootElement = dom.window.document.getElementById("root")!;
  const root = createRoot(rootElement);
  await act(async () => {
    root.render(
      <UiProvider container={rootElement}>
        <div className="transcript-scroller">
          <UrlChip href={PR_A}>#84001</UrlChip> <UrlChip href={PR_B}>#84002</UrlChip>
        </div>
      </UiProvider>,
    );
  });

  const [linkA, linkB] = [...rootElement.querySelectorAll<HTMLAnchorElement>("a.cv-chip")];
  linkA!.getBoundingClientRect = () =>
    ({ left: 20, top: 200, right: 100, bottom: 222, width: 80, height: 22 }) as DOMRect;
  linkB!.getBoundingClientRect = () =>
    ({ left: 106, top: 200, right: 186, bottom: 222, width: 80, height: 22 }) as DOMRect;

  return {
    rootElement,
    linkA: linkA!,
    linkB: linkB!,
    cards: () => [...rootElement.querySelectorAll<HTMLElement>(".cv-link-preview")],
    unmount: async () => {
      await act(async () => root.unmount());
      setChipHost(undefined);
    },
  };
}

function pointerEvent(type: string, x: number, y: number, relatedTarget: EventTarget | null = null) {
  return new dom.window.MouseEvent(type, { bubbles: true, clientX: x, clientY: y, relatedTarget });
}

test("hovering from GitHub link A directly to link B closes A at 0ms and opens B at 0ms", async () => {
  const { act } = await import("react");
  const { HOVER_INTENT, CARD_RESHOW_MS } = await import("../src/ui/hoverIntent");
  const env = await mountTwoGitHubLinks();
  jest.useFakeTimers();
  try {
    // Cold hover on link A: waits cardDwell.
    await act(async () => {
      env.linkA.dispatchEvent(pointerEvent("pointerover", 50, 210));
    });
    await act(async () => void jest.advanceTimersByTime(HOVER_INTENT.cardDwell - 1));
    expect(env.cards()).toHaveLength(0);
    await act(async () => void jest.advanceTimersByTime(1));
    expect(env.cards()).toHaveLength(1);
    expect(env.cards()[0]!.getAttribute("aria-label")).toBe("manaflow-ai/cmux#84001");

    // Move horizontally to adjacent GitHub link B: card A vanishes at 0ms, card B opens at 0ms.
    await act(async () => {
      env.linkA.dispatchEvent(pointerEvent("pointerout", 102, 210, env.linkB));
      env.linkB.dispatchEvent(pointerEvent("pointerover", 120, 210, env.linkA));
    });
    expect(env.cards()).toHaveLength(1);
    expect(env.cards()[0]!.getAttribute("aria-label")).toBe("manaflow-ai/cmux#84002");

    // Leave link B into empty space -> closes after cardGrace, then warm reshow opens link A at 0ms.
    await act(async () => {
      env.linkB.dispatchEvent(pointerEvent("pointerout", 500, 400, env.rootElement));
    });
    await act(async () => void jest.advanceTimersByTime(HOVER_INTENT.cardGrace));
    expect(env.cards()).toHaveLength(0);

    await act(async () => void jest.advanceTimersByTime(CARD_RESHOW_MS - 10));
    await act(async () => {
      env.linkA.dispatchEvent(pointerEvent("pointerover", 50, 210));
    });
    expect(env.cards()).toHaveLength(1);
    expect(env.cards()[0]!.getAttribute("aria-label")).toBe("manaflow-ai/cmux#84001");
  } finally {
    jest.useRealTimers();
    await env.unmount();
  }
});

test("Escape, transcript scroll, and link press immediately dismiss an open GitHub hover card", async () => {
  const { act } = await import("react");
  const env = await mountTwoGitHubLinks();
  try {
    // 1. Escape closes the card immediately.
    await act(async () => env.linkA.focus());
    expect(env.cards()).toHaveLength(1);
    await act(async () => {
      dom.window.document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    });
    expect(env.cards()).toHaveLength(0);

    // 2. Non-wheel transcript scroll closes the card immediately; scroll inside the card keeps it.
    await act(async () => env.linkB.focus());
    expect(env.cards()).toHaveLength(1);
    await act(async () => {
      env.cards()[0]!.dispatchEvent(new dom.window.Event("scroll", { bubbles: false }));
    });
    expect(env.cards()).toHaveLength(1);
    await act(async () => {
      env.rootElement
        .querySelector(".transcript-scroller")!
        .dispatchEvent(new dom.window.Event("scroll", { bubbles: false }));
    });
    expect(env.cards()).toHaveLength(0);

    // 3. Pressing down on the GitHub link closes the card immediately.
    await act(async () => env.linkA.focus());
    expect(env.cards()).toHaveLength(1);
    await act(async () => {
      env.linkA.dispatchEvent(pointerEvent("pointerdown", 50, 210));
    });
    expect(env.cards()).toHaveLength(0);
  } finally {
    await env.unmount();
  }
});

test("closing hover cards disable pointer-events immediately and clamp width inside narrow split panes", () => {
  const desktopCss = readFileSync(join(import.meta.dir, "../src/pages/shared/desktop.css"), "utf8");
  const linkCardCss = readFileSync(join(import.meta.dir, "../src/agent-session/acpmux/chips/linkCard.css"), "utf8");

  expect(desktopCss).toMatch(
    /:is\(\.ui-tooltip,\s*\.ui-title-tooltip\)\[data-ending-style\]\s*\{[^}]*pointer-events:\s*none/,
  );
  expect(desktopCss).toContain(".ui-tooltip.ui-card[data-tooltip-card]:not([data-ending-style])");
  expect(linkCardCss).toMatch(/\.cv-link-preview\[data-ending-style\]\s*\{[^}]*pointer-events:\s*none/);
  expect(linkCardCss).toContain("min-width:min(260px,calc(100vw - 24px))");
});
