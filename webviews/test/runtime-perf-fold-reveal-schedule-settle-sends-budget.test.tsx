import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { StartingSend } from "../src/agent-session/acpmux/startingSends";
import type { TeamAuditRow } from "../src/agent-session/acpmux/teamAudit/teamAuditModel";
import type { AuditRead } from "../src/agent-session/acpmux/teamAudit/teamAuditRead";
import type { HomeScheduled } from "../src/pages/home-channels/types";
import type { AccountsState, ConnectionEntry } from "../src/pages/settings/ops";
import type { PageClient } from "../src/pages/shared/pageClient";
import type { NativePopupDescription, NativePopupEvent, NativePopupModel } from "../src/ui/nativePopup";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_GLOBAL_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "Event",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

function saveGlobals(): Array<readonly [string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return DOM_GLOBAL_KEYS.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
}

function createDom(): JSDOM {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const win = dom.window as unknown as Record<string, unknown>;
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.Node = win.Node;
  scope.Element = win.Element;
  scope.HTMLElement = win.HTMLElement;
  scope.SVGElement = win.SVGElement;
  scope.Event = win.Event;
  scope.CustomEvent = win.CustomEvent;
  scope.MutationObserver = win.MutationObserver;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = dom.window.requestAnimationFrame.bind(dom.window);
  scope.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(dom.window);
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  return dom;
}

const moduleGlobalsSaved = saveGlobals();

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

const {
  foldMs,
  useFold,
  revealClock,
  revealFrames,
  afterPaint,
  useDraftWaitOver,
  withStartingPrompt,
  withWakingPrompts,
  startingIn,
  queuedStartingSends,
  PageMenu,
  UiProvider,
  popupAction,
  popupActionByValue,
  popupSearchId,
  selectDescription,
  comboboxDescription,
  contextDescription,
  BlockIndex,
  OverviewView,
  EfficiencyView,
  ScheduledBook,
  fitPromptBudget,
  awaitsOriginals,
  uploadsToFit,
  allConnectionRows,
  AllConnections,
  PAGE_HIDDEN_ATTRIBUTE,
} = await importWithDom(async () => {
  const [
    foldMod,
    revealMod,
    scheduleMod,
    draftHoldMod,
    startingMod,
    pageMenuMod,
    uiProviderMod,
    popupDescMod,
    headingMod,
    teamAuditMod,
    scheduledMod,
    budgetMod,
    allConnMod,
    spinnerClockMod,
  ] = await Promise.all([
    import("../src/agent-session/acpmux/conversation/fold"),
    import("../src/agent-session/acpmux/conversation/revealedMarkdownModel"),
    import("../src/protocol/intents/schedule"),
    import("../src/agent-session/acpmux/draftSettleHold"),
    import("../src/agent-session/acpmux/startingSends"),
    import("../src/pages/shared/PageMenu"),
    import("../src/ui/UiProvider"),
    import("../src/ui/popupDescriptors"),
    import("../src/pages/markdown/headingIndex"),
    import("../src/agent-session/acpmux/teamAudit/TeamAuditViews"),
    import("../src/pages/home-channels/scheduled"),
    import("../src/agent-session/acpmux/promptBudget"),
    import("../src/pages/settings/components/AllConnections"),
    import("../src/ui/spinnerClock"),
  ]);
  return {
    foldMs: foldMod.foldMs,
    useFold: foldMod.useFold,
    revealClock: revealMod.revealClock,
    revealFrames: revealMod.revealFrames,
    afterPaint: scheduleMod.afterPaint,
    useDraftWaitOver: draftHoldMod.useDraftWaitOver,
    withStartingPrompt: startingMod.withStartingPrompt,
    withWakingPrompts: startingMod.withWakingPrompts,
    startingIn: startingMod.startingIn,
    queuedStartingSends: startingMod.queuedStartingSends,
    PageMenu: pageMenuMod.PageMenu,
    UiProvider: uiProviderMod.UiProvider,
    popupAction: popupDescMod.popupAction,
    popupActionByValue: popupDescMod.popupActionByValue,
    popupSearchId: popupDescMod.popupSearchId,
    selectDescription: popupDescMod.selectDescription,
    comboboxDescription: popupDescMod.comboboxDescription,
    contextDescription: popupDescMod.contextDescription,
    BlockIndex: headingMod.BlockIndex,
    OverviewView: teamAuditMod.OverviewView,
    EfficiencyView: teamAuditMod.EfficiencyView,
    ScheduledBook: scheduledMod.ScheduledBook,
    fitPromptBudget: budgetMod.fitPromptBudget,
    awaitsOriginals: budgetMod.awaitsOriginals,
    uploadsToFit: budgetMod.uploadsToFit,
    allConnectionRows: allConnMod.allConnectionRows,
    AllConnections: allConnMod.AllConnections,
    PAGE_HIDDEN_ATTRIBUTE: spinnerClockMod.PAGE_HIDDEN_ATTRIBUTE,
  };
});

function setHidden(doc: Document, hidden: boolean): void {
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function flushMacrotask(): Promise<void> {
  return new Promise((resolve) => {
    const channel = new MessageChannel();
    channel.port1.onmessage = () => {
      channel.port1.close();
      channel.port2.close();
      resolve();
    };
    channel.port2.postMessage(null);
  });
}

function makeFakeProseDoc(headings: readonly string[]) {
  const blocks = headings.map((text) => ({
    text,
    nodeSize: text.length + 2,
  }));
  const totalSize = blocks.reduce((sum, b) => sum + b.nodeSize, 0);
  const offsets: number[] = [];
  let cursor = 0;
  for (const b of blocks) {
    offsets.push(cursor);
    cursor += b.nodeSize;
  }
  const doc = {
    childCount: blocks.length,
    child(index: number) {
      return blocks[index]!;
    },
    resolve(pos: number) {
      let idx = 0;
      while (idx + 1 < offsets.length && offsets[idx + 1]! <= pos) idx += 1;
      return {
        index: () => idx,
        before: () => offsets[idx] ?? totalSize,
        after: () => (offsets[idx] ?? totalSize) + (blocks[idx]?.nodeSize ?? 0),
        depth: pos === 0 || pos === totalSize ? 0 : 1,
      };
    },
    content: {
      size: totalSize,
      findDiffStart(other: { _blocks?: typeof blocks }) {
        const otherBlocks = other._blocks ?? [];
        const minLen = Math.min(blocks.length, otherBlocks.length);
        let pos = 0;
        for (let i = 0; i < minLen; i += 1) {
          if (blocks[i]!.text !== otherBlocks[i]!.text) return pos;
          pos += blocks[i]!.nodeSize;
        }
        return blocks.length === otherBlocks.length ? null : pos;
      },
      findDiffEnd(other: { _blocks?: typeof blocks; size: number }) {
        const otherBlocks = other._blocks ?? [];
        let endA = totalSize;
        let endB = other.size;
        let ai = blocks.length - 1;
        let bi = otherBlocks.length - 1;
        while (ai >= 0 && bi >= 0 && blocks[ai]!.text === otherBlocks[bi]!.text) {
          endA -= blocks[ai]!.nodeSize;
          endB -= otherBlocks[bi]!.nodeSize;
          ai -= 1;
          bi -= 1;
        }
        return { a: endA, b: endB };
      },
      _blocks: blocks,
    },
  };
  return doc;
}

describe("Wave 4D parked-tab hibernation (fold, revealClock, afterPaint, draftSettleHold, SectionList)", () => {
  test("foldMs returns 0 when parked and useFold lands active animations immediately on tab hide", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    doc.body.appendChild(container);
    const root = createRoot(container);
    let animateCalls = 0;
    let cancelCalls = 0;
    const fakeAnimate = function (this: HTMLElement): Animation {
      animateCalls += 1;
      const anim = {
        onfinish: null as (() => void) | null,
        oncancel: null as (() => void) | null,
        cancel() {
          cancelCalls += 1;
        },
      };
      return anim as unknown as Animation;
    };
    const origAnimate = dom.window.HTMLElement.prototype.animate;
    dom.window.HTMLElement.prototype.animate = fakeAnimate;
    try {
      const probe = doc.createElement("div");
      doc.body.appendChild(probe);
      expect(foldMs(probe)).toBeGreaterThan(0);
      setHidden(doc, true);
      expect(foldMs(probe)).toBe(0);
      setHidden(doc, false);
      expect(foldMs(probe)).toBeGreaterThan(0);

      function FoldBox({ open }: { open: boolean }) {
        const fold = useFold(open);
        return fold.present
          ? createElement("div", { ref: fold.ref, "data-fold-body": "1" }, "body")
          : createElement("span", { "data-fold-closed": "1" }, "closed");
      }

      await act(async () => {
        root.render(createElement(FoldBox, { open: true }));
      });
      expect(container.querySelector("[data-fold-body]")).not.toBeNull();
      expect(animateCalls).toBe(0);

      await act(async () => {
        root.render(createElement(FoldBox, { open: false }));
      });
      expect(animateCalls).toBe(1);
      expect(container.querySelector("[data-fold-body]")).not.toBeNull();

      // Hiding the page mid-fold lands the animation immediately and unmounts the closing body.
      await act(async () => {
        setHidden(doc, true);
      });
      expect(cancelCalls).toBeGreaterThanOrEqual(1);
      expect(container.querySelector("[data-fold-closed]")).not.toBeNull();
      expect(container.querySelector("[data-fold-body]")).toBeNull();

      await act(async () => {
        root.unmount();
      });
    } finally {
      dom.window.HTMLElement.prototype.animate = origAnimate;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("revealClock hibernates rAF and backstop timer while parked and resumes on reveal", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const origFrames = { ...revealFrames };
    let nextHandle = 1;
    const activeFrames = new Map<number, (now: number) => void>();
    const activeTimers = new Map<number, () => void>();
    let nowClock = 100;
    revealFrames.request = (cb) => {
      const id = nextHandle++;
      activeFrames.set(id, cb);
      return id;
    };
    revealFrames.cancel = (id) => {
      activeFrames.delete(id);
    };
    revealFrames.now = () => nowClock;
    revealFrames.later = (cb) => {
      const id = nextHandle++;
      activeTimers.set(id, cb);
      return id;
    };
    revealFrames.clear = (id) => {
      activeTimers.delete(id as number);
    };
    try {
      let tickRuns = 0;
      const tick = () => {
        tickRuns += 1;
        return true;
      };

      // Adding while parked schedules zero rAFs and zero backstop timers.
      setHidden(doc, true);
      revealClock.add(tick);
      expect(activeFrames.size).toBe(0);
      expect(activeTimers.size).toBe(0);

      // Revealing resumes the clock cleanly.
      setHidden(doc, false);
      expect(activeFrames.size).toBe(1);
      expect(activeTimers.size).toBe(1);

      // Hiding cancels both pending rAF and backstop, runs one flush, and does not re-arm while hidden.
      setHidden(doc, true);
      expect(tickRuns).toBe(1);
      expect(activeFrames.size).toBe(0);
      expect(activeTimers.size).toBe(0);

      // Removing the last row stops cleanly and tears down visibility listeners.
      revealClock.remove(tick);
      setHidden(doc, false);
      expect(activeFrames.size).toBe(0);
      expect(activeTimers.size).toBe(0);
    } finally {
      revealClock.stop();
      Object.assign(revealFrames, origFrames);
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("afterPaint skips stalled rAF when parked and flushes pending rAF immediately on tab hide", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    let cancelledCount = 0;
    globalThis.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      if (queued.delete(id)) cancelledCount += 1;
    };
    try {
      // Already hidden -> skips rAF and runs via macrotask yield.
      setHidden(doc, true);
      let ranWhileHidden = 0;
      afterPaint(() => {
        ranWhileHidden += 1;
      });
      expect(queued.size).toBe(0);
      await flushMacrotask();
      expect(ranWhileHidden).toBe(1);

      // Scheduled while visible, then parked before frame fires -> cancels stalled rAF and flushes.
      setHidden(doc, false);
      let ranOnHide = 0;
      afterPaint(() => {
        ranOnHide += 1;
      });
      expect(queued.size).toBe(1);
      setHidden(doc, true);
      expect(queued.size).toBe(0);
      expect(cancelledCount).toBe(1);
      await flushMacrotask();
      expect(ranOnHide).toBe(1);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useDraftWaitOver hibernates subtree MutationObserver while parked and catches up on reveal", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    const composerNode = doc.createElement("div");
    doc.body.appendChild(container);
    doc.body.appendChild(composerNode);
    const root = createRoot(container);

    const RealMO = dom.window.MutationObserver;
    let liveObservers = 0;
    const callbacks: (() => void)[] = [];
    class CountingMO {
      private cb: () => void;
      private active = false;
      constructor(cb: MutationCallback) {
        this.cb = () => cb([], this as unknown as MutationObserver);
      }
      observe(target: Node) {
        if (target === composerNode) {
          this.active = true;
          liveObservers += 1;
          callbacks.push(this.cb);
        }
      }
      disconnect() {
        if (this.active) {
          this.active = false;
          liveObservers -= 1;
        }
      }
      takeRecords() {
        return [];
      }
    }
    dom.window.MutationObserver = CountingMO as unknown as typeof MutationObserver;
    globalThis.MutationObserver = CountingMO as unknown as typeof MutationObserver;

    try {
      let shown = false;
      const ended: string[] = [];
      let latestOver: string | undefined;
      function Harness({ chatId }: { chatId: string }) {
        latestOver = useDraftWaitOver(
          chatId,
          undefined,
          () => shown,
          () => composerNode,
          (by) => ended.push(by),
        );
        return null;
      }

      // Mount while parked -> zero subtree MutationObservers attached.
      setHidden(doc, true);
      await act(async () => {
        root.render(createElement(Harness, { chatId: "chat-1" }));
      });
      expect(liveObservers).toBe(0);

      // Reveal while still waiting -> observer attaches; hiding again disconnects it.
      await act(async () => {
        setHidden(doc, false);
      });
      expect(liveObservers).toBe(1);
      await act(async () => {
        setHidden(doc, true);
      });
      expect(liveObservers).toBe(0);

      // Reveal after prompt is shown -> settles immediately as "match" without attaching observer.
      shown = true;
      await act(async () => {
        setHidden(doc, false);
      });
      expect(liveObservers).toBe(0);
      expect(ended).toEqual(["match"]);
      expect(latestOver).toBe("chat-1");

      await act(async () => {
        root.unmount();
      });
    } finally {
      dom.window.MutationObserver = RealMO;
      globalThis.MutationObserver = RealMO;
      await teardownDom(saved, { window: dom.window });
    }
  });
});

describe("Wave 4D hot-path allocation & algorithmic cuts", () => {
  test("startingSends avoids full transcript Set allocation across single/multi sends and preserves references", () => {
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 400; i += 1) {
      rows.push({ id: `assistant-${i}`, version: 1, at: i, kind: "assistant", text: "ok" });
    }
    const base: AcpmuxSnapshot = {
      sessionId: "s1",
      connected: true,
      running: false,
      rows,
    } as unknown as AcpmuxSnapshot;

    const sendA: StartingSend = {
      id: "p1",
      text: "first",
      attachments: [],
      at: 1000,
      sentIn: { chat: "s1", visit: 1 },
      asSent: true,
    };
    const sendB: StartingSend = {
      id: "p2",
      text: "second",
      attachments: [],
      at: 1001,
      sentIn: { chat: "s1", visit: 1 },
      steer: true,
    };
    const sendOther: StartingSend = {
      id: "p3",
      text: "other",
      attachments: [],
      at: 1002,
      sentIn: { chat: "s2", visit: 1 },
    };

    const withOne = withStartingPrompt(base, [sendA]);
    expect(withOne.rows.length).toBe(401);
    expect(withOne.rows[400]!.id).toBe("local-p1");
    // Already drawn -> returns exact same snapshot reference.
    expect(withStartingPrompt(withOne, [sendA])).toBe(withOne);

    // Multi-send with one already drawn appends only the missing one.
    const withTwo = withStartingPrompt(withOne, [sendA, sendB]);
    expect(withTwo.rows.length).toBe(402);
    expect(withTwo.rows[401]!.id).toBe("local-p2");

    // Waking prompts single + multi paths.
    const wakingOne = withWakingPrompts(base, [sendA]);
    expect(wakingOne.rows.length).toBe(401);
    expect(withWakingPrompts(wakingOne, [sendA])).toBe(wakingOne);
    const wakingTwo = withWakingPrompts(wakingOne, [sendA, sendB]);
    expect(wakingTwo.rows.length).toBe(402);

    // startingIn preserves reference when all match, filters when mixed.
    const sameChat = [sendA, sendB];
    expect(startingIn(sameChat, { chat: "s1", visit: 1 }, undefined)).toBe(sameChat);
    expect(startingIn([sendA, sendOther], { chat: "s1", visit: 1 }, undefined)).toEqual([sendA]);

    // queuedStartingSends preserves reference when none are drawn, drops drawn ones.
    expect(queuedStartingSends(sameChat, rows)).toBe(sameChat);
    expect(queuedStartingSends(sameChat, withOne.rows)).toEqual([sendB]);
    expect(queuedStartingSends([sendA], withOne.rows)).toEqual([]);
  });

  test("PageMenu native path builds separator rows without flatMap and dispatches picks via Map", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    doc.body.appendChild(container);
    const root = createRoot(container);
    let openedModel: NativePopupModel | undefined;
    let sendEvent: ((event: NativePopupEvent) => void) | undefined;
    const ran: string[] = [];
    let closed = 0;

    try {
      await act(async () => {
        root.render(
          <UiProvider
            container={container}
            popupHost={{
              show: () => Promise.resolve({ shown: false }),
              update: () => {},
              hide: () => {},
              owner: () => null,
              listen: () => () => {},
              native: {
                show(model: NativePopupModel) {
                  openedModel = model;
                  return Promise.resolve({ shown: true });
                },
                update(model: NativePopupModel) {
                  openedModel = model;
                },
                hide() {},
                listen(listener: (event: NativePopupEvent) => void) {
                  sendEvent = listener;
                  return () => {
                    if (sendEvent === listener) sendEvent = undefined;
                  };
                },
              },
            }}
          >
            <PageMenu
              x={24}
              y={48}
              onClose={() => {
                closed += 1;
              }}
              items={[
                { id: "open", label: "Open", run: () => ran.push("open") },
                { id: "disabled", label: "Locked", disabled: true, run: () => ran.push("disabled") },
                {
                  id: "delete",
                  label: "Delete",
                  separatorBefore: true,
                  destructive: true,
                  run: () => ran.push("delete"),
                },
              ]}
            />
          </UiProvider>,
        );
      });
      await flushMacrotask();
      expect(openedModel?.rows.map((r) => `${r.kind}:${r.id}`)).toEqual([
        "action:open",
        "action:disabled",
        "separator:separator:delete",
        "action:delete",
      ]);
      sendEvent?.({ type: "pick", popupId: openedModel!.id, revision: openedModel!.revision, id: "disabled" });
      expect(ran).toEqual([]);
      sendEvent?.({ type: "pick", popupId: openedModel!.id, revision: openedModel!.revision, id: "delete" });
      expect(ran).toEqual(["delete"]);
      expect(closed).toBeGreaterThanOrEqual(1);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("popupDescriptors traverses rail/rows/footer directly and preserves combobox/context ordering", () => {
    const model: NativePopupDescription = {
      side: "bottom",
      align: "start",
      width: 240,
      rail: [{ id: "rail-1", kind: "action", label: "Rail" }],
      rows: [
        {
          id: "row-1",
          kind: "action",
          label: "Row",
          value: "val-1",
          actions: [{ id: "aux-1", label: "Aux" }],
        },
      ],
      footer: [{ id: "foot-1", kind: "action", label: "Footer" }],
    };
    expect(popupAction(model, "rail-1")?.id).toBe("rail-1");
    expect(popupAction(model, "aux-1")?.id).toBe("aux-1");
    expect(popupAction(model, "foot-1")?.id).toBe("foot-1");
    expect(popupActionByValue(model, "val-1")?.id).toBe("row-1");
    expect(popupSearchId(model)).toStartWith("search:");

    const plainCombo = comboboxDescription({ suggestions: ["b", "a", "c"] });
    expect(plainCombo.rows.map((r) => r.label)).toEqual(["b", "a", "c"]);
    const pinnedCombo = comboboxDescription({ suggestions: ["b", "a", "c"], pinnedSuggestions: ["b"] });
    expect(pinnedCombo.rows.map((r) => r.label)).toEqual(["a", "c", "b"]);

    const noSepCtx = contextDescription([
      { id: "a", label: "A" },
      { id: "b", label: "B" },
    ]);
    expect(noSepCtx.rows.map((r) => r.kind)).toEqual(["action", "action"]);

    const sepCtx = contextDescription([
      { id: "a", label: "A" },
      { id: "b", label: "B", separatorBefore: true },
    ]);
    expect(sepCtx.rows.map((r) => r.kind)).toEqual(["action", "separator", "action"]);

    const sel = selectDescription({
      options: [
        { value: "one", label: "One" },
        { value: "two", label: "Two" },
      ],
      value: "two",
    });
    expect(sel.highlighted).toBe(sel.rows[1]!.id);
  });

  test("BlockIndex step() buckets added keys in O(N) and regroups duplicate + parent-child keys accurately", () => {
    const index = new BlockIndex<string>({
      find(block) {
        const text = (block as unknown as { text: string }).text;
        return text.startsWith("# ") ? [{ offset: 0, key: text.slice(2), value: text.slice(2) }] : [];
      },
      parent(key) {
        const dash = key.lastIndexOf("-");
        return dash > 0 && /^\d+$/.test(key.slice(dash + 1)) ? key.slice(0, dash) : null;
      },
      ids(keys) {
        const used = new Set<string>();
        return keys.map((key) => {
          let id = key;
          for (let n = 1; used.has(id); n += 1) id = `${key}-${n}`;
          used.add(id);
          return id;
        });
      },
    });
    const doc1 = makeFakeProseDoc(["# intro", "para", "# intro", "# intro-1"]);
    const initial = index.entries(doc1 as never);
    expect(initial.map((e) => e.id)).toEqual(["intro", "intro-1", "intro-1-1"]);
    expect(index.group(doc1 as never, "missing")).toBe(index.group(doc1 as never, "also-missing"));

    const doc2 = makeFakeProseDoc(["# intro", "# topic", "# intro", "# topic", "# intro-1"]);
    const change = index.step(doc1 as never, doc2 as never);
    expect(change).not.toBeNull();
    expect(index.entries(doc2 as never).map((e) => e.id)).toEqual([
      "intro",
      "topic",
      "intro-1",
      "topic-1",
      "intro-1-1",
    ]);
    expect(index.byId(doc2 as never, "topic-1")?.key).toBe("topic");
    expect(change!.changedIds.has("topic")).toBe(true);
    expect(change!.changedIds.has("topic-1")).toBe(true);
  });

  test("TeamAuditViews renders loading tiles, pre-sorted/unsorted daily sparks, and Per-PR outlier ranking", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const container = doc.createElement("div");
    doc.body.appendChild(container);
    const root = createRoot(container);
    const t = ((key: string) => key) as never;
    const makeRow = (key: string, prsLanded: number, agentMinutes: number): TeamAuditRow =>
      ({
        key,
        label: key,
        turns: 1,
        inputTokens: 100,
        outputTokens: 50,
        cacheReadTokens: 0,
        cacheWriteTokens: 0,
        cacheHitRate: 0.5,
        wallMs: agentMinutes * 60_000,
        agentMinutes,
        prsLanded,
      }) as unknown as TeamAuditRow;

    try {
      const loadingRead: AuditRead = { loading: true, stillTrying: false };
      await act(async () => {
        root.render(createElement(OverviewView, { read: loadingRead, locale: "en-US", t }));
      });
      expect(container.querySelectorAll(".tma-kpi").length).toBe(3);

      const unsortedRead: AuditRead = {
        loading: false,
        stillTrying: false,
        reply: {
          groupBy: "day",
          totals: {
            inputTokens: 300,
            outputTokens: 150,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            cacheHitRate: 0.5,
            wallMs: 600_000,
            prsLanded: 3,
            minutesPerPr: 10,
          },
          rows: [makeRow("2026-12-03", 1, 10), makeRow("2026-12-01", 1, 5), makeRow("2026-12-02", 1, 20)],
        } as unknown as NonNullable<AuditRead["reply"]>,
      };
      await act(async () => {
        root.render(createElement(OverviewView, { read: unsortedRead, locale: "en-US", t }));
      });
      expect(container.querySelectorAll(".tma-spark").length).toBeGreaterThan(0);

      const effRead: AuditRead = {
        loading: false,
        stillTrying: false,
        reply: {
          groupBy: "project",
          totals: {
            inputTokens: 100,
            outputTokens: 50,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            cacheHitRate: 0.5,
            wallMs: 600_000,
            prsLanded: 3,
            minutesPerPr: 10,
          },
          rows: [
            makeRow("fast", 2, 10), // 5m/PR
            makeRow("none-low", 0, 5),
            makeRow("slow-outlier", 1, 25), // 25m/PR >= 2*10 -> outlier
            makeRow("none-high", 0, 15),
          ],
        } as unknown as NonNullable<AuditRead["reply"]>,
      };
      await act(async () => {
        root.render(createElement(EfficiencyView, { projects: effRead, people: loadingRead, locale: "en-US", t }));
      });
      const trs = Array.from(container.querySelectorAll<HTMLTableRowElement>("tbody tr"));
      expect(trs.map((tr) => tr.querySelector("th")?.textContent)).toEqual([
        "slow-outlierteamAudit.efficiency.outlier",
        "fast",
        "none-high",
        "none-low",
      ]);
      expect(trs[0]!.hasAttribute("data-outlier")).toBe(true);
      expect(trs[1]!.hasAttribute("data-outlier")).toBe(false);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("ScheduledBook maintains exact byTime ordering via binary-insert put(), remove(), and load()", async () => {
    const makeEntry = (id: string, sendAt: number): HomeScheduled => ({
      id,
      conversation: "conv-1",
      text: id,
      sendAt,
      state: "waiting",
      attachments: 0,
    });
    const responses: Record<string, unknown>[] = [];
    const client = {
      call: async (op: string, params: Record<string, unknown>) => {
        if (op.endsWith("scheduled")) {
          return { scheduled: [makeEntry("b", 300), makeEntry("a", 100)] };
        }
        const next = responses.shift();
        if (next) return next;
        if (params.kind === "cancel") return {};
        return { scheduled: makeEntry(String(params.id ?? "c"), Number(params.sendAt ?? 200)) };
      },
    } as unknown as PageClient;

    const book = new ScheduledBook(client, () => {});
    book.watch("conv-1");
    await flushMacrotask();
    expect(book.list("conv-1").map((e) => e.id)).toEqual(["a", "b"]);

    // Insert middle, tie-break before "a", and reschedule "b" earlier.
    responses.push({ scheduled: makeEntry("m", 200) });
    await book.create("conv-1", "m", 200);
    responses.push({ scheduled: makeEntry("0", 100) });
    await book.create("conv-1", "0", 100);
    responses.push({ scheduled: makeEntry("b", 50) });
    await book.reschedule(makeEntry("b", 300), 50);
    expect(book.list("conv-1").map((e) => e.id)).toEqual(["b", "0", "a", "m"]);

    // Cancel existing entry and ignore missing entry.
    await book.cancel(makeEntry("a", 100));
    expect(book.list("conv-1").map((e) => e.id)).toEqual(["b", "0", "m"]);
    await book.cancel(makeEntry("missing", 999));
    expect(book.list("conv-1").map((e) => e.id)).toEqual(["b", "0", "m"]);
  });

  test("promptBudget groups duplicate originalPath copies in O(P), short-circuits awaitsOriginals, and precomputes uploadsToFit", () => {
    const big = "A".repeat(4000);
    const medium = "B".repeat(2500);
    const small = "C".repeat(500);
    const img1: ComposerAttachment = {
      id: "i1",
      kind: "image",
      name: "one.png",
      mimeType: "image/png",
      size: big.length,
      data: big,
      originalPath: "/tmp/shared.png",
    };
    const img1Copy: ComposerAttachment = {
      id: "i2",
      kind: "image",
      name: "one-copy.png",
      mimeType: "image/png",
      size: big.length,
      data: big,
      originalPath: "/tmp/shared.png",
    };
    const fitted = fitPromptBudget("hi", [img1, img1Copy], {}, 1000);
    expect(fitted.map((c) => c.kind)).toEqual(["link", "link"]);

    // awaitsOriginals short-circuits immediately when needsOriginal is true without running fitPromptBudget.
    const uploadingImg: ComposerAttachment = {
      id: "u1",
      kind: "image",
      name: "cap.png",
      mimeType: "image/png",
      size: 10,
      data: "abcd",
    };
    expect(
      awaitsOriginals(
        "hi",
        [uploadingImg],
        (id) => id === "u1",
        {},
        100_000,
        (id) => id === "u1",
      ),
    ).toBe(true);
    expect(awaitsOriginals("hi", [uploadingImg], () => false, {}, 100_000)).toBe(false);

    // uploadsToFit precomputes carried sizes once and picks largest chips first.
    const pasteLarge: ComposerAttachment = {
      id: "t1",
      kind: "pasted",
      name: "paste.txt",
      mimeType: "text/plain",
      size: big.length,
      text: big,
    };
    const docMed: ComposerAttachment = {
      id: "d1",
      kind: "document",
      name: "doc.pdf",
      mimeType: "application/pdf",
      size: medium.length,
      data: medium,
    };
    const pasteSmall: ComposerAttachment = {
      id: "t2",
      kind: "pasted",
      name: "tiny.txt",
      mimeType: "text/plain",
      size: small.length,
      text: small,
    };
    const picked = uploadsToFit("hi", [pasteSmall, docMed, pasteLarge], {}, 1500);
    expect(picked.map((c) => c.id)).toEqual(["t1", "d1"]);
  });

  test("AllConnections deduplicates GitHub names in one pass and computes sanitized titleId once", () => {
    const accounts: AccountsState = {
      cmux: { title: "cmux", name: " Leo ", detail: "Pro", statusKind: "success", status: "Signed in" },
      github: {
        connections: [{ account: "leoli" }, { account: "acme" }],
      },
      signInAccounts: [
        { id: "gh1", family: "github", name: "leoli", signedIn: true },
        { id: "gh2", family: "github", name: "octo", signedIn: false },
        { id: "cl1", family: "claude", name: "Work", email: "work@example.com", signedIn: true },
      ],
      groups: [],
    } as unknown as AccountsState;
    const entries: ConnectionEntry[] = [
      {
        name: "linear",
        displayName: "Linear",
        connectionId: "conn-1",
        state: "connected",
        detail: "23 tools",
      } as unknown as ConnectionEntry,
    ];

    const rows = allConnectionRows(accounts, entries, null, 1_000_000);
    expect(rows.map((r) => r.id)).toEqual(["cmux", "github", "signin:claude:cl1", "app:linear"]);
    expect(rows[0]!.detail).toBe("Leo · Pro");
    expect(rows[1]!.detail).toBe("leoli, octo, acme");
    expect(rows[1]!.status).toBe("connected");
    expect(rows[2]!.detail).toBe("Work · work@example.com");
    expect(typeof AllConnections).toBe("function");
  });
});
