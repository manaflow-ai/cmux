// Regression tests for the Restart-to-Update cached-view -> interactive bridge:
// 1. Inline retained tail (`__cmuxRestoredTail`) hydrates synchronously on render 1 with zero
//    `chat.tail.get` IPC round trips and seeds `tailCache` for direct attach reuse.
// 2. Malformed or absent inline tails safely fall back to `observeHostTail`.
// 3. `watchLiveComposer` carves the interactive composer hole synchronously on attach when mounted.
// 4. `reportChatSnapshot` bridges keydown directly to live interactive UI without swallowing when
//    live is drawn and aligned, while continuing to swallow input when live is unseen or misaligned.
// 5. `reportChatSnapshot` scrolls the cached copy on wheel while live rows are still laying out
//    (zero blank flash) and bridges to live once ready.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { consumeInlineRestoredTail, watchRestoredTail } from "../restoredTail";
import { forgetTail, keptTail } from "../tailCache";
import { removeChatSnapshot, reportChatSnapshot } from "./live";
import { showsLiveComposer, watchLiveComposer } from "./liveComposer";
import { SNAPSHOT_HOST_TAG, SNAPSHOT_LIVE_GLOBAL, SNAPSHOT_SHOWN_GLOBAL } from "./shared";

function rect(x: number, y: number, w: number, h: number): DOMRect {
  return {
    x,
    y,
    width: w,
    height: h,
    top: y,
    left: x,
    right: x + w,
    bottom: y + h,
    toJSON: () => ({ x, y, width: w, height: h }),
  } as DOMRect;
}

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

function withDom(html: string) {
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  const doc = win.document;
  const scope = globalThis as Record<string, unknown>;
  const hadWin = "window" in scope;
  const hadDoc = "document" in scope;
  const hadNode = "Node" in scope;
  const hadElement = "Element" in scope;
  const hadHTMLElement = "HTMLElement" in scope;
  const prev = {
    window: scope.window,
    document: scope.document,
    Node: scope.Node,
    Element: scope.Element,
    HTMLElement: scope.HTMLElement,
  };
  scope.window = win;
  scope.document = doc;
  scope.Node = win.Node;
  scope.Element = win.Element;
  scope.HTMLElement = win.HTMLElement;
  cleanups.push(() => {
    removeChatSnapshot(doc);
    if (hadWin) scope.window = prev.window;
    else delete scope.window;
    if (hadDoc) scope.document = prev.document;
    else delete scope.document;
    if (hadNode) scope.Node = prev.Node;
    else delete scope.Node;
    if (hadElement) scope.Element = prev.Element;
    else delete scope.Element;
    if (hadHTMLElement) scope.HTMLElement = prev.HTMLElement;
    else delete scope.HTMLElement;
  });
  return { win, doc };
}

function sampleTail(sessionId: string, status: "idle" | "running" = "idle") {
  return {
    events: [
      {
        sessionId,
        seq: 1,
        at: 1000,
        dir: "mux",
        kind: "user_message",
        msg: { text: "make restart fast" },
      },
      {
        sessionId,
        seq: 2,
        at: 2000,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: "bridged straight to interactive" },
            },
          },
        },
      },
    ],
    summary: { sessionId, status },
  };
}

test("consumeInlineRestoredTail hydrates synchronously, seeds tailCache, and clears the one-shot global", () => {
  const { win } = withDom("<!doctype html><body><main id='root'></main></body>");
  const session = `inline-sync-${Date.now()}`;
  cleanups.push(() => forgetTail(session));

  win.__cmuxRestoredChat = session;
  win.__cmuxRestoredTail = sampleTail(session, "running");

  const restored = consumeInlineRestoredTail();
  expect(restored).toBeDefined();
  expect(restored?.session).toBe(session);
  expect(restored?.keptRunning).toBe(true);
  expect(restored?.snapshot.rows.length).toBeGreaterThan(0);
  // Seeded in memory so `direct.ts` also hits cache with zero `chat.tail.get` IPC round trips.
  expect(keptTail(session)?.events.length).toBe(2);
  // Consumed once so subsequent mounts do not replay stale globals.
  expect("__cmuxRestoredTail" in win).toBe(false);
  expect(consumeInlineRestoredTail()).toBeUndefined();
});

test("watchRestoredTail consumes late inline tail on cmux-restored-chat with zero host IPC, and falls back when malformed", () => {
  const { win } = withDom("<!doctype html><body><main id='root'></main></body>");
  const session = `inline-late-${Date.now()}`;
  cleanups.push(() => forgetTail(session));

  let ipcCalls = 0;
  win.cmuxBridge = {
    request: () => {
      ipcCalls += 1;
      return Promise.resolve(null);
    },
  };

  let drawnRows = 0;
  const stop = watchRestoredTail((snapshot) => {
    drawnRows = snapshot.rows.length;
  });
  cleanups.push(stop);

  win.__cmuxRestoredChat = session;
  win.__cmuxRestoredTail = sampleTail(session);
  win.dispatchEvent(new win.Event("cmux-restored-chat"));

  expect(drawnRows).toBeGreaterThan(0);
  expect(ipcCalls).toBe(0);

  // Malformed inline tail safely returns undefined without throwing.
  const badSession = `inline-bad-${Date.now()}`;
  cleanups.push(() => forgetTail(badSession));
  win.__cmuxRestoredChat = badSession;
  win.__cmuxRestoredTail = { invalid: true };
  expect(consumeInlineRestoredTail()).toBeUndefined();
});

test("watchLiveComposer carves the live composer hole synchronously on attach without waiting for rAF", () => {
  const composerMarkup =
    '<form class="acpmux-composer"><div class="acpmux-composer-box"><div class="acpmux-composer-prompt" contenteditable="true">draft</div><button class="chip">Bypass permissions</button></div></form>';
  const { win, doc } = withDom(
    `<!doctype html><body><main id="root" style="opacity: 0;">${composerMarkup}</main></body>`,
  );
  win.CSS = { supports: () => true } as unknown as typeof win.CSS;
  let rafCalls = 0;
  win.requestAnimationFrame = (() => {
    rafCalls += 1;
    return rafCalls;
  }) as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = () => {};

  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = composerMarkup;
  doc.body.appendChild(host);

  const liveBox = doc.querySelector<HTMLElement>("#root .acpmux-composer-box")!;
  const copyBox = shadow.querySelector<HTMLElement>(".acpmux-composer-box")!;
  liveBox.getBoundingClientRect = () => rect(20, 500, 760, 80);
  copyBox.getBoundingClientRect = () => rect(20, 500, 760, 80);
  Object.defineProperty(win, "innerWidth", { configurable: true, value: 800 });
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 600 });

  const stop = watchLiveComposer(doc);
  cleanups.push(stop);

  expect(showsLiveComposer()).toBe(true);
  expect(rafCalls).toBe(0);
  expect(doc.getElementById("root")!.style.visibility).toBe("hidden");
  expect(liveBox.style.visibility).toBe("visible");
});

test("reportChatSnapshot bridges keydown straight to live when drawn and aligned, and swallows when unseen", () => {
  const { win, doc } = withDom(
    '<!doctype html><body><main id="root" style="opacity: 0;"><div class="acpmux-scroll"><div class="acpmux-row"><div class="cv-message">hi</div></div></div><div class="acpmux-dock"><div class="acpmux-composer"></div></div></main></body>',
  );
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML =
    '<div class="acpmux-scroll"><div class="acpmux-row"><div class="cv-message">hi</div></div></div><div class="acpmux-dock"><div class="acpmux-composer"></div></div>';
  doc.body.appendChild(host);

  const wireRects = (scope: ParentNode, dockTop: number) => {
    const scroller = scope.querySelector<HTMLElement>(".acpmux-scroll")!;
    Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 400 });
    scroller.getBoundingClientRect = () => rect(0, 0, 800, 400);
    scope.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 0, 800, 40);
    scope.querySelector<HTMLElement>(".cv-message")!.getBoundingClientRect = () => rect(0, 0, 800, 40);
    scope.querySelector<HTMLElement>(".acpmux-dock")!.getBoundingClientRect = () => rect(0, dockTop, 800, 100);
    scope.querySelector<HTMLElement>(".acpmux-composer")!.getBoundingClientRect = () => rect(0, dockTop + 10, 800, 80);
  };
  wireRects(shadow, 400);
  wireRects(doc.getElementById("root")!, 400);

  win[SNAPSHOT_SHOWN_GLOBAL] = { at: 0 };
  win[SNAPSHOT_LIVE_GLOBAL] = { drawn: true };

  let receivedByTarget = false;
  doc.body.addEventListener("keydown", () => {
    receivedByTarget = true;
  });

  reportChatSnapshot(() => Promise.resolve(null));

  const key = new win.KeyboardEvent("keydown", {
    key: "k",
    code: "KeyK",
    metaKey: true,
    cancelable: true,
    bubbles: true,
  });
  doc.body.dispatchEvent(key);

  // Bridged straight to interactive: copy removed, root revealed, keydown NOT swallowed!
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
  expect(doc.getElementById("root")!.style.opacity).toBe("");
  expect(key.defaultPrevented).toBe(false);
  expect(receivedByTarget).toBe(true);

  // Safety check: when live is NOT drawn yet, keydown MUST still be swallowed.
  const host2 = doc.createElement(SNAPSHOT_HOST_TAG);
  host2.attachShadow({ mode: "open" }).innerHTML = shadow.innerHTML;
  doc.body.appendChild(host2);
  doc.getElementById("root")!.style.opacity = "0";
  win[SNAPSHOT_SHOWN_GLOBAL] = { at: 0 };
  win[SNAPSHOT_LIVE_GLOBAL] = { drawn: false };

  let receivedWhileUnseen = false;
  doc.body.addEventListener("keydown", () => {
    receivedWhileUnseen = true;
  });
  reportChatSnapshot(() => Promise.resolve(null));

  const unseenKey = new win.KeyboardEvent("keydown", { key: "Enter", code: "Enter", cancelable: true, bubbles: true });
  doc.body.dispatchEvent(unseenKey);
  expect(unseenKey.defaultPrevented).toBe(true);
  expect(receivedWhileUnseen).toBe(false);
});

test("reportChatSnapshot scrolls the cached copy on wheel while live rows have not laid out, avoiding a blank flash", () => {
  const { win, doc } = withDom(
    '<!doctype html><body><main id="root" style="opacity: 0;"><div class="acpmux-scroll"></div></main></body>',
  );
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = '<div class="acpmux-scroll"><div class="acpmux-row">saved</div></div>';
  doc.body.appendChild(host);

  const copyScroller = shadow.querySelector<HTMLElement>(".acpmux-scroll")!;
  Object.defineProperty(copyScroller, "clientHeight", { configurable: true, value: 400 });
  copyScroller.getBoundingClientRect = () => rect(0, 0, 800, 400);
  shadow.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 0, 800, 40);
  copyScroller.scrollTop = 100;

  const liveScroller = doc.querySelector<HTMLElement>("#root .acpmux-scroll")!;
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 0 });

  win[SNAPSHOT_SHOWN_GLOBAL] = { at: 0 };
  reportChatSnapshot(() => Promise.resolve(null));

  // While live scroller is unlaid out (clientHeight === 0), wheel scrolls cached copy without blanking.
  const wheel1 = new win.WheelEvent("wheel", { deltaY: 60, bubbles: true });
  doc.body.dispatchEvent(wheel1);
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).not.toBeNull();
  expect(copyScroller.scrollTop).toBe(160);

  // Once live scroller has laid out with rows, wheel bridges cleanly to live.
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 400 });
  liveScroller.getBoundingClientRect = () => rect(0, 0, 800, 400);
  liveScroller.innerHTML = '<div class="acpmux-row">live</div>';
  liveScroller.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 0, 800, 40);

  const wheel2 = new win.WheelEvent("wheel", { deltaY: 30, bubbles: true });
  doc.body.dispatchEvent(wheel2);
  expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
  expect(doc.getElementById("root")!.style.opacity).toBe("");
});

test("removeChatSnapshot carries wheel-scrolled row reading position from cached copy to live transcript", () => {
  const { win, doc } = withDom(
    '<!doctype html><body><main id="root" style="opacity: 0;"><div class="acpmux-scroll"></div></main></body>',
  );
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML =
    '<div class="acpmux-scroll"><div class="acpmux-row" data-row-id="row-5">saved 5</div><div class="acpmux-row" data-row-id="row-6">saved 6</div></div>';
  doc.body.appendChild(host);

  const copyScroller = shadow.querySelector<HTMLElement>(".acpmux-scroll")!;
  Object.defineProperty(copyScroller, "clientHeight", { configurable: true, value: 400 });
  Object.defineProperty(copyScroller, "scrollHeight", { configurable: true, value: 2400 });
  copyScroller.getBoundingClientRect = () => rect(0, 0, 800, 400);
  const copyRow5 = shadow.querySelector<HTMLElement>('[data-row-id="row-5"]')!;
  const copyRow6 = shadow.querySelector<HTMLElement>('[data-row-id="row-6"]')!;
  copyRow5.getBoundingClientRect = () => rect(0, 20, 800, 80);
  copyRow6.getBoundingClientRect = () => rect(0, 100, 800, 80);
  copyScroller.scrollTop = 1800;

  const liveScroller = doc.querySelector<HTMLElement>("#root .acpmux-scroll")!;
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 0 });

  win[SNAPSHOT_SHOWN_GLOBAL] = { at: 0 };
  reportChatSnapshot(() => Promise.resolve(null));

  // Reader wheels up while live transcript has not laid out yet.
  doc.body.dispatchEvent(new win.WheelEvent("wheel", { deltaY: -220, bubbles: true }));
  expect(copyScroller.scrollTop).toBe(1580);

  // Live transcript mounts at bottom (scrollTop 2000), so row-5 is 400px above the live viewport top.
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 400 });
  Object.defineProperty(liveScroller, "scrollHeight", { configurable: true, value: 2400 });
  liveScroller.scrollTop = 2000;
  liveScroller.getBoundingClientRect = () => rect(0, 0, 800, 400);
  liveScroller.innerHTML =
    '<div class="acpmux-row" data-row-id="row-5">live 5</div><div class="acpmux-row" data-row-id="row-6">live 6</div>';
  liveScroller.querySelector<HTMLElement>('[data-row-id="row-5"]')!.getBoundingClientRect = () =>
    rect(0, -400, 800, 80);
  liveScroller.querySelector<HTMLElement>('[data-row-id="row-6"]')!.getBoundingClientRect = () =>
    rect(0, -320, 800, 80);

  // Swap removes the copy and aligns liveScroller so row-5 stays at +20px (scrollTop 2000 + (-400 - 20) = 1580).
  expect(removeChatSnapshot(doc)).toBe(true);
  expect(liveScroller.scrollTop).toBe(1580);
});
