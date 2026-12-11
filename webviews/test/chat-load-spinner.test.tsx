// l10n-allow-file: regression fixture text, not shipped UI.
// cmux#48605: a chat still reading its rows showed an empty pane with no sign it was loading.
import { afterAll, expect, jest, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
// Pierre's registered elements read their own DOM constructors at import time.
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// jsdom has no layout. A tall viewport mounts every row of these small conversations.
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
const { PANE_MARK_DELAY_MS } = await import("../src/agent-session/acpmux/paneLoadingTiming");

afterAll(async () => {
  setPaneLanguage("en");
  await teardownDom(saved, { window: dom.window, scope });
});

const reply: AcpmuxRow = { id: "reply", kind: "assistant", version: 1, at: 2, text: "The review is complete." };
const marks = () =>
  [...document.body.querySelectorAll("output.acpmux-pane-mark, .acpmux-older-loading")].map((node) =>
    node.getAttribute("aria-label"),
  );

test("a chat still reading its rows announces loading until the rows arrive", async () => {
  const root = createRoot(document.getElementById("root")!);
  const draw = (rows: AcpmuxRow[], loading: boolean) =>
    act(async () =>
      root.render(
        <VirtualTranscript
          rows={rows}
          sessionId="chat"
          loading={loading}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await draw([], true);
    expect(marks()).toEqual(["Loading chat…"]);
    await draw([reply], true);
    expect(marks()).toEqual([]);
    await draw([reply], false);
    expect(marks()).toEqual([]);
    expect(document.body.textContent).toContain("The review is complete.");
  } finally {
    await act(async () => root.unmount());
  }
});

test("a read chat with no rows (a new chat) has no loading status", async () => {
  const root = createRoot(document.getElementById("root")!);
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={[]}
          sessionId="new"
          loading={false}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(marks()).toEqual([]);
  } finally {
    await act(async () => root.unmount());
  }
});

// Leo, 2026-12-01: "the whole loading spinner or whatever just seems to pop up way too much, where you could
// instead just simply like not flicker the spinner like that. Just show what should be there."
const paneSpinner = ".acpmux-pane-spinner";
const spinnersDrawn = () => document.body.querySelectorAll(paneSpinner).length;
const transcript = (rows: AcpmuxRow[], loading: boolean, sessionId: string) => (
  <VirtualTranscript
    rows={rows}
    sessionId={sessionId}
    loading={loading}
    onToggleActivity={() => {}}
    expanded={new Set()}
  />
);

test("switching to a chat whose rows come in within the pane's beat never draws a spinner", async () => {
  const root = createRoot(document.getElementById("root")!);
  // Count every spinner that mounts in the loading mark, however briefly.
  let mounts = 0;
  const watch = new MutationObserver((records) => {
    for (const record of records)
      for (const node of record.addedNodes)
        if (node instanceof dom.window.Element && (node.matches(paneSpinner) || node.querySelector(paneSpinner)))
          mounts += 1;
  });
  watch.observe(document.body, { childList: true, subtree: true });
  // The pane's beat is the behavior under test: fake timers move the clock, so a loaded runner
  // that wakes late can neither fail this nor hide a spinner drawn early.
  jest.useFakeTimers();
  try {
    for (const chat of ["a", "b", "c"]) {
      await act(async () => root.render(transcript([], true, chat)));
      expect(marks()).toEqual(["Loading chat…"]);
      await act(async () => void jest.advanceTimersByTime(120));
      await act(async () => root.render(transcript([reply], false, chat)));
    }
    await act(async () => void jest.advanceTimersByTime(PANE_MARK_DELAY_MS + 100));
    await act(async () => {
      await Promise.resolve();
    });
    expect(mounts).toBe(0);
  } finally {
    watch.disconnect();
    jest.useRealTimers();
    await act(async () => root.unmount());
  }
});

test("a chat still loading past the pane's beat shows its spinner", async () => {
  const root = createRoot(document.getElementById("root")!);
  jest.useFakeTimers();
  try {
    await act(async () => root.render(transcript([], true, "slow")));
    expect(spinnersDrawn()).toBe(0);
    await act(async () => void jest.advanceTimersByTime(PANE_MARK_DELAY_MS - 1));
    expect(spinnersDrawn()).toBe(0);
    await act(async () => void jest.advanceTimersByTime(1));
    expect(spinnersDrawn()).toBe(1);
    await act(async () => root.render(transcript([reply], false, "slow")));
    expect(spinnersDrawn()).toBe(0);
  } finally {
    jest.useRealTimers();
    await act(async () => root.unmount());
  }
});
