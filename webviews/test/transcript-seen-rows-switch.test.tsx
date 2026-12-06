// The rows on screen go to `onSeenRows` (App marks the chat read through them). A commit reports its own
// rows, chat and callback: a chat switch never hands the new chat the old chat's rows, and a row a reply
// appends is reported in the commit that draws it. A seq from the other chat would mark the new one read
// past its end (direct.ts `markSeenThrough` keeps the highest seq), and its unread state would be lost.
import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
setDefaultTimeout(60_000);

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
  innerHeight: 900,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 600 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 900 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ChatTimeline } = await import("../src/agent-session/acpmux/timeline/ChatTimeline");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const chat = (prefix: string, count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`${prefix}-user-${index}`, "user", `Question ${index}`),
    row(`${prefix}-answer-${index}`, "assistant", `Answer ${index}.\n\nA second paragraph.`),
    { ...row(`${prefix}-end-${index}`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

test("a chat switch reports only the new chat's rows, and a row a reply appends is reported when drawn", async () => {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  const seen: { session: string; ids: string[] }[] = [];
  const draw = (session: string, rows: readonly AcpmuxRow[]) =>
    act(async () =>
      root.render(
        <ChatTimeline
          rows={turnView(rows, new Set())}
          sessionId={session}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onSeenRows={(shown) => seen.push({ session, ids: shown.map((each) => each.id) })}
        />,
      ),
    );
  // The rows on screen are told in the commit that draws them, or at most a frame after it (the anchored list
  // tells them once a frame, so a scroll that renders nothing still tells them).
  const frame = () =>
    act(async () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve())));
  try {
    await draw("a", chat("a", 20));
    await frame();
    expect(seen.some((each) => each.session === "a")).toBe(true);

    await draw("b", chat("b", 20));
    await frame();
    const forB = seen.filter((each) => each.session === "b");
    expect(forB.length).toBeGreaterThan(0);
    expect(forB.flatMap((each) => each.ids).filter((id) => /(^|-)a-/.test(id))).toEqual([]);

    const grown = [...chat("b", 20), row("b-user-20", "user", "One more question")];
    seen.length = 0;
    await draw("b", grown);
    await frame();
    expect(seen.flatMap((each) => each.ids)).toContain("b-user-20");

    // A switch in the frame of the last chat's commit, before anything of that commit could be told late.
    seen.length = 0;
    await draw("a", chat("a", 20));
    await draw("b", grown);
    await frame();
    const late = seen.filter((each) => each.session === "b");
    expect(late.length).toBeGreaterThan(0);
    expect(late.flatMap((each) => each.ids).filter((id) => /(^|-)a-/.test(id))).toEqual([]);
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
});
