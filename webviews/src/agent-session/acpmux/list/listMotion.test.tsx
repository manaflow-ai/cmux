// l10n-allow-file: test fixture messages, not shipped UI.
// Row motion is the same in both lists: each case here mounts a live chat's transcript once as the
// shipped list (VirtualTranscript's TranscriptView) and once as the anchored list (list/AnchoredList.tsx,
// behind `#anchoredList=1`), and expects the same rows to enter, fade in or draw in place.
//
// The cases are the shipped list's own (test/chat-open-breakpoint.test.tsx,
// test/transcript-load-fade.test.tsx, test/transcript-late-row-send-clock.test.tsx), with the page
// away, an empty chat's first send, a late page of older history and a collapsible's ask to be held.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import { actTurn, until } from "../../../../test/support/until";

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
  location: dom.window.location,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  Range: dom.window.Range,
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
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|CustomEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
/// Every Web Animation the transcript starts (the cold open's fade is one).
const fades: Element[] = [];
(dom.window.HTMLElement.prototype as unknown as { animate: unknown }).animate = function (this: Element) {
  fades.push(this);
  return { cancel() {}, finish() {}, onfinish: null, playState: "running" };
};
// The arrival windows read `performance.now()`: the cases move that clock instead of waiting.
const realNow = performance.now.bind(performance);
let clockSkew = 0;
performance.now = () => realNow() + clockSkew;

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../App");
const { ANCHORED_COLLAPSE_EVENT } = await import("../conversation/foldAnchor");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");
const { anchoredListEnabled } = await import("./listFlag");
const { liveExpectations } = await import("../conversation/layoutWatch");
const { resetFlickerLogForTests, startFlickerLog } = await import("../flickerLog");

afterAll(async () => {
  performance.now = realNow;
  dom.window.location.hash = "";
  await teardownDom(saved, { window: dom.window, scope });
});

/// An hour before the test opens any chat: history.
const past = Date.now() - 3_600_000;
const old = (id: string, kind: string, text: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  version: 1,
  at: past,
  kind,
  text,
  ...fields,
});
/// A row made as it arrives.
const live = (id: string, kind: string, text: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow =>
  old(id, kind, text, { at: Date.now(), ...fields });
const turns = (from: number, count: number) =>
  Array.from({ length: count }, (_, index) => {
    const n = from + index;
    return live(`${n % 2 ? "reply" : "prompt"}-${n}`, n % 2 ? "assistant" : "user", `Message ${n}`);
  });

const ENTER = ["acpmux-row--enter", "acpmux-row--message-enter"];
type Props = {
  coldOpen?: number;
  loading?: boolean;
  sends?: number;
  onColdOpenShown?: (open: number) => void;
  sessionId?: string;
};

const LISTS = ["shipped", "anchored"] as const;
for (const list of LISTS) {
  function mount(name: string) {
    // Named both ways, so the case draws the list it says whichever one is the default.
    dom.window.location.hash = list === "anchored" ? "#anchoredList=1" : "#anchoredList=0";
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    const render = (rows: AcpmuxRow[], props: Props = {}) =>
      act(async () => {
        root.render(
          <VirtualTranscript
            streams
            rows={rows}
            sessionId={`${list}-${name}`}
            onToggleActivity={() => {}}
            expanded={new Set()}
            {...props}
          />,
        );
        await new Promise((resolve) => setTimeout(resolve, 0));
      });
    const node = (id: string) => host.querySelector<HTMLElement>(`[data-row-id="${id}"]`);
    const has = (id: string, ...classes: string[]) => classes.some((name) => node(id)?.classList.contains(name));
    return {
      host,
      render,
      node,
      /// The rows drawn with a motion: an entrance or the load fade.
      animated: () =>
        [...host.querySelectorAll<HTMLElement>(".acpmux-row--enter, .acpmux-row--message-enter, .cmux-load-fade")].map(
          (each) => each.closest("[data-row-id]")?.getAttribute("data-row-id"),
        ),
      enters: (id: string) => has(id, ...ENTER),
      fading: (id: string) => has(id, "cmux-load-fade"),
      older: (id: string) => has(id, "acpmux-row--older"),
      unmount: async () => {
        await act(async () => root.unmount());
        releaseReaderScroll();
        host.remove();
      },
    };
  }
  /// Runs `run` on a page that is hidden, then shows it again and lets its first frames pass.
  const whileAway = async (run: () => Promise<void>) => {
    const page = dom.window.document;
    const tell = () => act(async () => void page.dispatchEvent(new dom.window.Event("visibilitychange")));
    Object.defineProperty(page, "visibilityState", { configurable: true, get: () => "hidden" });
    try {
      await tell();
      await run();
    } finally {
      delete (page as unknown as Record<string, unknown>).visibilityState;
      await tell();
      // The page's first frames back pass (shared/pageReveal.ts asked for its two before these).
      await act(
        () =>
          new Promise<void>((resolve) =>
            requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(resolve, 0))),
          ),
      );
    }
  };

  describe(`the ${list} list`, () => {
    test("draws this list", () => {
      mount("flag");
      expect(anchoredListEnabled()).toBe(list === "anchored");
    });

    test("a reconnect's replay redraws the rows in place; a row that arrives after the open enters", async () => {
      const view = mount("replay");
      try {
        const prompt = old("prompt", "user", "Look around");
        const reply = old("reply", "assistant", "Done looking around.");
        await view.render([prompt, reply].map((item) => ({ ...item, frame: `${item.id}@1` })));
        expect(view.animated()).toEqual([]);
        await view.render([prompt, reply].map((item) => ({ ...item, version: 2, frame: `${item.id}@2` })));
        expect(view.animated()).toEqual([]);
        await view.render([prompt, reply, live("next", "user", "And now?")]);
        expect(view.animated()).toEqual(["next"]);
        expect(view.enters("next")).toBe(true);
      } finally {
        await view.unmount();
      }
    });

    test("history that lands after the open has loaded draws in place", async () => {
      const view = mount("late-history");
      try {
        const shown = [old("p1", "user", "First"), old("r1", "assistant", "First reply")];
        await view.render(shown);
        await view.render([...shown, old("p2", "user", "Second"), old("r2", "assistant", "Second reply")]);
        expect(view.animated()).toEqual([]);
      } finally {
        await view.unmount();
      }
    });

    test("more rows than a live update brings draw in place", async () => {
      const view = mount("batch");
      try {
        const shown = [old("p1", "user", "First"), old("r1", "assistant", "First reply")];
        await view.render(shown);
        clockSkew += 1000;
        await view.render([...shown, ...turns(10, 5)]);
        expect(view.animated()).toEqual([]);
      } finally {
        await view.unmount();
      }
    });

    test("a prompt sent in a batch pops in when the send pop is on; the rows with it draw in place", async () => {
      const view = mount("pop");
      const root = dom.window.document.documentElement;
      try {
        const shown = [old("p1", "user", "First"), old("r1", "assistant", "First reply")];
        await view.render(shown);
        clockSkew += 1000;
        root.setAttribute("data-send-pop", "on");
        const batch = turns(20, 5);
        await view.render([...shown, ...batch]);
        expect(view.animated()).toEqual(batch.filter((item) => item.kind === "user").map((item) => item.id));
      } finally {
        root.removeAttribute("data-send-pop");
        await view.unmount();
      }
    });

    test("the running turn's live line enters with its prompt, and a refill does not play it again", async () => {
      const view = mount("live-line");
      try {
        // A turn that starts after the open, however long the first render takes.
        const at = Date.now() + 60_000;
        const prompt = old("prompt", "user", "Go", { at });
        const line = () => old("liveThinking", "thinking", "", { at, below: true });
        await view.render([prompt]);
        await view.render([prompt, line()]);
        expect(view.enters("liveThinking")).toBe(true);
        // The pane clears and refills the same running turn.
        await view.render([]);
        await view.render([prompt, line()]);
        expect(view.enters("liveThinking")).toBe(false);
      } finally {
        await view.unmount();
      }
    });

    test("an empty chat's first send enters with its thinking line", async () => {
      const view = mount("first-send");
      try {
        await view.render(
          [live("local-p", "user", "A first question"), live("liveThinking", "thinking", "", { below: true })],
          { sends: 1 },
        );
        expect(view.enters("local-p")).toBe(true);
        expect(view.enters("liveThinking")).toBe(true);
      } finally {
        await view.unmount();
      }
    });

    test("a chat mounted with its rows, no send of this pane, draws them in place", async () => {
      const view = mount("first-rows");
      try {
        await view.render([
          live("local-p", "user", "A first question"),
          live("liveThinking", "thinking", "", { below: true }),
        ]);
        expect(view.animated()).toEqual([]);
      } finally {
        await view.unmount();
      }
    });

    test("a row that arrives while the page is away draws in place, the next one after the return enters", async () => {
      const view = mount("away");
      try {
        const shown = [old("p1", "user", "First"), old("r1", "assistant", "First reply")];
        await view.render(shown);
        const missed = live("missed", "assistant", "While you were away");
        await whileAway(() => view.render([...shown, missed]));
        expect(view.animated()).toEqual([]);
        await view.render([...shown, missed, live("seen", "user", "Back")]);
        expect(view.animated()).toEqual(["seen"]);
      } finally {
        await view.unmount();
      }
    });

    test("a row that arrives under the reader's wheel draws settled, the next one after it rests enters", async () => {
      const view = mount("wheel");
      try {
        const existing = turns(0, 6);
        await view.render(existing);
        const scroller = view.node("prompt-0")!.closest(".acpmux-scroll")!;
        await act(async () => {
          scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -18.25, bubbles: true }));
        });
        const arriving = live("scroll-arrival", "assistant", "A reply arriving under the wheel");
        await view.render([...existing, arriving]);
        expect(view.node(arriving.id)).not.toBeNull();
        expect(view.animated()).toEqual([]);
        releaseReaderScroll();
        clockSkew += 2000;
        const later = live("after-wheel", "assistant", "The next reply after the gesture");
        await view.render([...existing, arriving, later]);
        expect(view.animated()).toEqual(["after-wheel"]);
      } finally {
        await view.unmount();
      }
    });

    test("a sent prompt's thinking row takes the send's clock, across finished work and a second send", async () => {
      const view = mount("send-marker");
      try {
        const history = [old("h1", "user", "Earlier"), old("h2", "assistant", "Earlier reply")];
        await view.render(history, { sends: 0 });
        // The send counts before the client has the prompt's row.
        await view.render(history, { sends: 1 });
        const prompt = live("marker-prompt", "user", "A new question");
        const rows = [
          ...history,
          prompt,
          live("working-marker", "working", "Working for"),
          live("finished-marker-1", "activity", "Ran a command"),
          live("thinking-marker", "thinking", "Thinking", { verbKey: prompt.id, below: true }),
        ];
        await view.render(rows, { sends: 1 });
        expect(view.node("thinking-marker")?.getAttribute("data-send-thinking")).toBe("true");
        await view.render(rows, { sends: 2 });
        const second = live("second-prompt", "user", "Another question");
        await view.render(
          [...rows, second, live("second-thinking", "thinking", "Thinking", { verbKey: second.id, below: true })],
          { sends: 2 },
        );
        expect(view.node("second-thinking")?.getAttribute("data-send-thinking")).toBe("true");
      } finally {
        await view.unmount();
      }
    });

    test("a thinking row of a prompt this pane did not send takes no send clock", async () => {
      const view = mount("no-send-marker");
      try {
        const history = [old("h1", "user", "Earlier"), old("h2", "assistant", "Earlier reply")];
        await view.render(history, { sends: 0 });
        const prompt = live("other-prompt", "user", "From another pane");
        await view.render(
          [...history, prompt, live("other-thinking", "thinking", "Thinking", { verbKey: prompt.id, below: true })],
          { sends: 0 },
        );
        expect(view.node("other-thinking")?.hasAttribute("data-send-thinking")).toBe(false);
      } finally {
        await view.unmount();
      }
    });

    test("a sent prompt's running worked header takes the send clock without delayed fade", async () => {
      const view = mount("send-header-marker");
      try {
        const history = [old("h1", "user", "Earlier"), old("h2", "assistant", "Earlier reply")];
        await view.render(history, { sends: 0 });
        await view.render(history, { sends: 1 });
        const prompt = live("header-prompt", "user", "New prompt");
        const sentHeader = live(`worked-${prompt.id}`, "worked", "Working for", { turnPhase: "running" });
        const otherHeader = live("worked-other", "worked", "Working for", { turnPhase: "running" });
        await view.render(
          [
            ...history,
            prompt,
            sentHeader,
            otherHeader,
            live("header-thinking", "thinking", "Thinking", { verbKey: prompt.id, below: true }),
          ],
          { sends: 1 },
        );
        expect(view.node(sentHeader.id)?.getAttribute("data-send-thinking")).toBe("true");
        expect(view.node(otherHeader.id)?.hasAttribute("data-send-thinking")).toBe(false);
      } finally {
        await view.unmount();
      }
    });

    test("rows that land after a blank first paint while the chat loads fade in once", async () => {
      const view = mount("load-blank");
      try {
        await view.render([], { loading: true });
        const first = turns(0, 6);
        await view.render(first, { loading: true });
        for (const item of first) expect(view.fading(item.id)).toBe(true);
        // The read lands: rows under and above the first chunk fade too.
        const more = [...turns(100, 4), ...first, ...turns(6, 4)];
        await view.render(more, { loading: false });
        for (const item of turns(6, 4)) expect(view.fading(item.id)).toBe(true);
        // Above it: by the load fade or by the older-history fade, never both, never none.
        for (const item of turns(100, 4)) {
          expect(view.older(item.id) || view.fading(item.id)).toBe(true);
          expect(view.older(item.id) && view.fading(item.id)).toBe(false);
        }
        // A streamed version of a faded row keeps its node and its one fade.
        const before = view.node("reply-9");
        await view.render(
          more.map((item) => (item.id === "reply-9" ? { ...item, text: "Message 9 more", version: 2 } : item)),
          { loading: false },
        );
        expect(view.node("reply-9")).toBe(before);
      } finally {
        await view.unmount();
      }
    });

    test("rows at the first paint never take the load fade, and a row after the load enters live", async () => {
      const view = mount("load-ready");
      try {
        const ready = turns(0, 6);
        await view.render(ready, { loading: true });
        for (const item of ready) expect(view.fading(item.id)).toBe(false);
        const read = [...ready, ...turns(6, 4)];
        await view.render(read, { loading: false });
        for (const item of turns(6, 4)) expect(view.fading(item.id)).toBe(true);
        for (const item of ready) expect(view.fading(item.id)).toBe(false);
        // Well past the load's window (shared/loadFade.ts LOAD_FADE_WINDOW_MS).
        clockSkew += 1000;
        await view.render([...read, live("prompt-10", "user", "Live prompt")], { loading: false });
        expect(view.fading("prompt-10")).toBe(false);
        expect(view.enters("prompt-10")).toBe(true);
      } finally {
        await view.unmount();
      }
    });

    test("a chat that never loaded keeps the live entrance", async () => {
      const view = mount("load-off");
      try {
        await view.render([], { loading: false });
        await view.render([live("prompt-0", "user", "First prompt")], { loading: false });
        expect(view.fading("prompt-0")).toBe(false);
        expect(view.enters("prompt-0")).toBe(true);
      } finally {
        await view.unmount();
      }
    });

    test("a chat read cold fades in once and tells its open shown; the read behind it draws in place", async () => {
      fades.length = 0;
      const view = mount("cold");
      const shown: number[] = [];
      const onColdOpenShown = (open: number) => shown.push(open);
      try {
        const slice = [old("p1", "user", "First"), old("r1", "assistant", "First reply")];
        await view.render([], { coldOpen: 1, onColdOpenShown });
        expect(fades.length).toBe(0);
        await view.render(slice, { coldOpen: 1, onColdOpenShown });
        expect(fades.length).toBe(1);
        expect((fades[0] as HTMLElement).classList.contains("acpmux-scroll")).toBe(true);
        expect(shown).toEqual([1]);
        const read = [...slice, old("p2", "user", "Second"), old("r2", "assistant", "Second reply")];
        await view.render(read, { coldOpen: 1, onColdOpenShown });
        expect(view.animated()).toEqual([]);
        // The pane clears and refills the chat as a new cold open: it shows at once, no second fade.
        await view.render([], { coldOpen: 2, onColdOpenShown });
        await view.render(read, { coldOpen: 2, onColdOpenShown });
        expect(fades.length).toBe(1);
        expect(shown).toEqual([1, 2]);
        expect(view.animated()).toEqual([]);
      } finally {
        await view.unmount();
      }
    });

    test("a transcript mounted again over a chat this page drew shows at once", async () => {
      const rows = [old("p1", "user", "First"), old("r1", "assistant", "First reply")];
      const first = mount("remount");
      await first.render(rows);
      await first.unmount();
      fades.length = 0;
      const again = mount("remount");
      try {
        await again.render(rows, { coldOpen: 3 });
        expect(fades.length).toBe(0);
        expect(again.animated()).toEqual([]);
      } finally {
        await again.unmount();
      }
    });

    test("a page of older history that lands late, with the reader at rest at the top, fades in", async () => {
      const view = mount("older-late");
      try {
        const shown = turns(10, 4);
        await view.render(shown);
        clockSkew += 1000;
        const page = turns(0, 6).map((item) => ({ ...item, at: past }));
        await view.render([...page, ...shown]);
        // Each list mounts its own window of the page: every row of it that is drawn fades.
        const drawn = page.filter((item) => view.node(item.id));
        expect(drawn.length).toBeGreaterThan(0);
        for (const item of drawn) expect(view.older(item.id)).toBe(true);
        expect(view.animated()).toEqual([]);
        for (const item of shown) expect(view.older(item.id)).toBe(false);
      } finally {
        await view.unmount();
      }
    });

    test("a page of older history that lands under the reader's wheel draws in full ink", async () => {
      const view = mount("older-scroll");
      try {
        const shown = turns(10, 4);
        await view.render(shown);
        clockSkew += 1000;
        const scroller = view.node(shown[0]!.id)!.closest(".acpmux-scroll")!;
        await act(async () => {
          scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -18.25, bubbles: true }));
        });
        const page = turns(0, 6).map((item) => ({ ...item, at: past }));
        await view.render([...page, ...shown]);
        expect(page.some((item) => view.node(item.id))).toBe(true);
        for (const item of page) expect(view.older(item.id)).toBe(false);
        expect(view.animated()).toEqual([]);
        clockSkew += 2000;
      } finally {
        await view.unmount();
      }
    });

    test("the chat switch motion plays on another chat's first rows, and not on the page's first chat", async () => {
      scope.cmuxExperiments = { "chat-switch-motion": "fade" };
      const view = mount("switch");
      try {
        fades.length = 0;
        await view.render([old("p1", "user", "First"), old("r1", "assistant", "First reply")]);
        expect(fades.length).toBe(0);
        // A chat read cold: the play draws it, so the cold open's own fade does not run as well.
        const other = { sessionId: `${list}-switch-to`, coldOpen: 7 };
        await view.render([old("p2", "user", "Other"), old("r2", "assistant", "Other reply")], other);
        // Compared by identity: a failed match on DOM nodes makes the runner print the whole page.
        expect(fades.map((each) => each === view.node("p2")!.closest(".acpmux-scroll"))).toEqual([true]);
        // A later draw of the same chat plays nothing again.
        await view.render([old("p2", "user", "Other"), old("r2", "assistant", "Other reply")], other);
        expect(fades.length).toBe(1);
      } finally {
        delete scope.cmuxExperiments;
        fades.length = 0;
        await view.unmount();
      }
    });

    test("a mounted transcript is counted once by the flicker log", async () => {
      const batches: string[] = [];
      startFlickerLog(dom.window as unknown as Window, (events) => batches.push(...events.map((event) => event.kind)));
      const view = mount("mount-mark");
      try {
        await view.render([old("p1", "user", "First"), old("r1", "assistant", "First reply")]);
        await view.render([
          old("p1", "user", "First"),
          old("r1", "assistant", "First reply"),
          live("p2", "user", "Next"),
        ]);
      } finally {
        resetFlickerLogForTests();
        await view.unmount();
      }
      expect(batches.filter((kind) => kind === "transcript-mount")).toEqual(["transcript-mount"]);
    });

    test("a collapsible's ask to be held is answered", async () => {
      // The watcher runs when asked: the anchored list tells it of a move only while it does.
      const hadStorage = "localStorage" in scope;
      if (!hadStorage) scope.localStorage = dom.window.localStorage;
      dom.window.localStorage.setItem("cmux.layoutWatch", "1");
      const view = mount("collapse");
      try {
        await view.render([
          old("p1", "user", "First"),
          old("r1", "assistant", "First reply"),
          old("p2", "user", "Second"),
        ]);
        const inRow = view.node("r1")!.firstElementChild ?? view.node("r1")!;
        const ask = new dom.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, { bubbles: true, cancelable: true });
        inRow.dispatchEvent(ask);
        expect(ask.defaultPrevented).toBe(true);
        // The layout watcher hears of the move before it happens: the rows under the row may move.
        expect(liveExpectations().map((each) => [each.reason, each.anchorRow, [...(each.rows ?? [])]])).toEqual([
          ["disclosure", "r1", ["p2"]],
        ]);
      } finally {
        dom.window.localStorage.removeItem("cmux.layoutWatch");
        if (!hadStorage) delete scope.localStorage;
        await view.unmount();
      }
    });

    test("a shipped typed disclosure ask is canceled for both opening and closing", async () => {
      const view = mount("typed-collapse");
      try {
        await view.render([
          old("p1", "user", "First"),
          old("r1", "assistant", "First reply"),
          old("p2", "user", "Second"),
        ]);
        await until(() => view.node("r1") !== null, actTurn);
        const inRow = view.node("r1")!.firstElementChild ?? view.node("r1")!;
        for (const opening of [true, false]) {
          const event = new dom.window.CustomEvent(ANCHORED_COLLAPSE_EVENT, {
            bubbles: true,
            cancelable: true,
            detail: opening,
          });
          await act(async () => {
            inRow.dispatchEvent(event);
          });
          if (list === "shipped") expect(event.defaultPrevented).toBe(true);
        }
      } finally {
        await view.unmount();
      }
    });
  });
}
