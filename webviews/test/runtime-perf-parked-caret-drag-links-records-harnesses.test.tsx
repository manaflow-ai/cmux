import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { frameCaretScroll } from "../src/agent-session/acpmux/composer/frameCaretScroll";
import { helpRows, searchHelp } from "../src/agent-session/acpmux/composerHelp";
import {
  heldMapBySeq,
  journalEndOf,
  mergeEventRecordsBySort,
  readTurnRetry,
  type EventRecord,
} from "../src/agent-session/acpmux/direct/records";
import {
  chatFolderChoices,
  chatOwnFolder,
  isCloudMirrorFolder,
  startedCloudFolderName,
} from "../src/agent-session/acpmux/folderlessCloud";
import { cardItems, dedupeDefects } from "../src/pages/changelog/notesCheck";
import { summarizeHighlights } from "../src/pages/changelog/updateSummary";
import { accountRows, accountsFor, planName } from "../src/pages/settings/harnesses";
import { stringifySettingsSearch, validateSettingsSearch } from "../src/pages/settings/router";
import { resolveSettingsLink, settingsLinkIds, splitSettingsPath } from "../src/pages/settings/settingsLinks";
import { startPopupResize } from "../src/ui/popupResizeDrag";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("PR #2av parked-tab frameCaretScroll & popupResizeDrag rAF deferral", () => {
  let dom: JSDOM;
  let savedGlobals: Record<string, unknown>;
  let nextFrameId: number;
  let queuedFrames: Map<number, FrameRequestCallback>;
  let cancelledIds: number[];

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>");
    nextFrameId = 1;
    queuedFrames = new Map();
    cancelledIds = [];
    savedGlobals = {
      window: globalThis.window,
      document: globalThis.document,
      Element: globalThis.Element,
      HTMLElement: globalThis.HTMLElement,
      Node: globalThis.Node,
      Event: globalThis.Event,
      PointerEvent: (globalThis as Record<string, unknown>).PointerEvent,
      MutationObserver: globalThis.MutationObserver,
      getComputedStyle: globalThis.getComputedStyle,
      requestAnimationFrame: globalThis.requestAnimationFrame,
      cancelAnimationFrame: globalThis.cancelAnimationFrame,
    };

    const raf = (cb: FrameRequestCallback): number => {
      const id = nextFrameId++;
      queuedFrames.set(id, cb);
      return id;
    };
    const caf = (id: number): void => {
      if (queuedFrames.delete(id)) cancelledIds.push(id);
    };

    Object.assign(dom.window, {
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
    });
    Object.assign(globalThis, {
      window: dom.window,
      document: dom.window.document,
      Element: dom.window.Element,
      HTMLElement: dom.window.HTMLElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      MutationObserver: dom.window.MutationObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
    });
  });

  afterEach(() => {
    for (const [key, value] of Object.entries(savedGlobals)) {
      if (value === undefined) delete (globalThis as Record<string, unknown>)[key];
      else (globalThis as Record<string, unknown>)[key] = value;
    }
    dom.window.close();
  });

  const runQueuedFrames = () => {
    const entries = [...queuedFrames.entries()];
    queuedFrames.clear();
    for (const [, cb] of entries) cb(0);
  };

  test("frameCaretScroll cancels queued rAF on hide, suppresses parked requests, and catches up on reveal", async () => {
    const doc = dom.window.document;
    const editorEl = doc.createElement("div");
    doc.body.append(editorEl);

    let scrollCalls = 0;
    const fakeView = {
      dom: editorEl,
      isDestroyed: false,
      state: { selection: { empty: true }, tr: { scrollIntoView: () => ({}) } },
      scrollToSelection: () => {
        scrollCalls++;
      },
      dispatch: () => {},
    };

    const plugin = frameCaretScroll();
    const viewHandle = plugin.spec.view!(fakeView as never);
    const handler = plugin.props.handleScrollToSelection!;

    // Queue a caret scroll frame while visible, then park before it fires.
    expect(handler.call(plugin, fakeView as never)).toBe(true);
    expect(queuedFrames.size).toBe(1);

    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);
    expect(scrollCalls).toBe(0);

    // Additional scroll requests while parked schedule no frames.
    expect(handler.call(plugin, fakeView as never)).toBe(true);
    expect(queuedFrames.size).toBe(0);

    // Reveal catches up and scrolls once.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(scrollCalls).toBe(1);

    viewHandle.destroy?.();
  });

  test("startPopupResize cancels queued drag rAF on hide and catches up on reveal", async () => {
    const doc = dom.window.document;
    const positioner = doc.createElement("div");
    const popup = doc.createElement("div");
    const grip = doc.createElement("div");
    positioner.append(popup);
    popup.append(grip);
    doc.body.append(positioner);

    positioner.getBoundingClientRect = () =>
      ({ left: 100, top: 100, right: 340, bottom: 260, width: 240, height: 160 }) as DOMRect;
    popup.getBoundingClientRect = () =>
      ({ left: 100, top: 100, right: 340, bottom: 260, width: 240, height: 160 }) as DOMRect;

    const ended: Array<{ width?: number; height?: number }> = [];
    const started = startPopupResize(
      {
        button: 0,
        clientX: 340,
        clientY: 180,
        pointerId: 1,
        currentTarget: grip,
        preventDefault: () => {},
        stopPropagation: () => {},
      },
      {
        popup,
        axes: "width",
        fromEnd: false,
        fromTop: false,
        least: { width: 160, height: 100 },
        bound: { left: 0, right: 800, bottom: 600 },
        onEnd: (size) => ended.push(size),
      },
    );
    expect(started).toBe(true);

    // Move pointer while visible -> queues 1 rAF.
    const move1 = new dom.window.Event("pointermove") as unknown as PointerEvent;
    Object.defineProperties(move1, { clientX: { value: 400 }, clientY: { value: 180 }, pointerId: { value: 1 } });
    doc.dispatchEvent(move1);
    expect(queuedFrames.size).toBe(1);

    // Park before the frame runs: rAF must be cancelled.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // Further pointermove while parked queues no frames.
    const move2 = new dom.window.Event("pointermove") as unknown as PointerEvent;
    Object.defineProperties(move2, { clientX: { value: 440 }, clientY: { value: 180 }, pointerId: { value: 1 } });
    doc.dispatchEvent(move2);
    expect(queuedFrames.size).toBe(0);

    // Reveal reschedules the drag frame and applies width 340 (240 + 100).
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(popup.style.width).toBe("340px");

    const up = new dom.window.Event("pointerup") as unknown as PointerEvent;
    Object.defineProperties(up, { pointerId: { value: 1 } });
    doc.dispatchEvent(up);
    expect(ended).toEqual([{ width: 340 }]);
  });
});

describe("PR #2av hoisted regex & zero-spread hot-path helpers", () => {
  test("settingsLinks resolveSettingsLink, settingsLinkIds, and splitSettingsPath", () => {
    expect(splitSettingsPath("/accounts/github/")).toEqual({ section: "accounts", focus: "github" });
    expect(splitSettingsPath("///")).toEqual({ section: undefined, focus: undefined });
    const link = resolveSettingsLink("connections", "github");
    expect(link.section).toBe("accounts");
    expect(link.target).toBe('[data-card="github-connection"]');
    const ids = settingsLinkIds();
    expect(ids.some((entry) => entry.id === "connections/github")).toBe(true);
    expect(ids.some((entry) => entry.id === "api-key")).toBe(true);
  });

  test("direct/records readTurnRetry, journalEndOf, heldMapBySeq, and mergeEventRecordsBySort", () => {
    expect(
      readTurnRetry({
        attempt: 2,
        maxRetries: 5,
        errorStatus: 503,
        error: "  overloaded  ",
        cause: "timeout",
        host: "api.example.com",
        retryAt: 12345,
        line: "busy",
        showAfterMs: 0,
      }),
    ).toEqual({
      attempt: 2,
      maxRetries: 5,
      errorStatus: 503,
      error: "overloaded",
      cause: "timeout",
      host: "api.example.com",
      retryAt: 12345,
      line: "busy",
      showAfterMs: 0,
    });
    expect(journalEndOf(new Error("cursor_future: afterSeq 90 is beyond the last event 42"))).toBe(42);
    expect(journalEndOf("other error")).toBeUndefined();
    const r1: EventRecord = { seq: 2, at: 0, dir: "in", kind: "event", msg: { v: 1 } };
    const r2: EventRecord = { seq: 1, at: 0, dir: "in", kind: "event", msg: { v: 2 } };
    const r3: EventRecord = { seq: 2, at: 0, dir: "in", kind: "event", msg: { v: 3 } };
    expect(heldMapBySeq([r1, r2]).get(1)).toBe(r2);
    expect(mergeEventRecordsBySort([r1, r2], [r3])).toEqual([r2, r3]);
  });

  test("settings/router validateSettingsSearch and stringifySettingsSearch", () => {
    const validated = validateSettingsSearch({
      focus: "terminal.fontSize",
      machine: "mac_01",
      environment: "env_0123456789abcdef01234567",
      recoverySession: "sess:1@host",
      machineName: "  Studio  ",
      fromSend: "1",
      changed: 1,
    });
    expect(validated).toEqual({
      focus: "terminal.fontSize",
      machine: "mac_01",
      environment: "env_0123456789abcdef01234567",
      recoverySession: "sess:1@host",
      machineName: "Studio",
      fromSend: true,
      changed: true,
    });
    expect(stringifySettingsSearch({ focus: "a.b", empty: "", off: false, on: true })).toBe("?focus=a.b&on=1");
  });

  test("changelog/updateSummary summarizeHighlights filters generic entries and caps phrases", () => {
    const summary = summarizeHighlights({
      language: "en",
      moreCount: 5,
      items: [
        { id: "fixes-and-improvements", title: "Fixes and improvements", summary: null, category: "improved" },
        { id: "a", title: "Sidebar groups take a palette color", summary: null, category: "new" },
        { id: "b", title: "Sidebar clicks never drag", summary: null, category: "fixed" },
        { id: "c", title: "Sidebar icons stay aligned", summary: null, category: "improved" },
      ],
    } as never);
    expect(summary.rows.length).toBe(1);
    expect(summary.rows[0]!.phrases.length).toBe(2);
    expect(summary.more).toBe(6);
  });

  test("composerHelp helpRows and searchHelp pre-strip leading slashes", () => {
    const t = (key: string) => key;
    const rows = helpRows(
      [
        { name: "resume", description: "Resume a chat", source: "cmux" } as never,
        { name: "help", description: "Excluded", source: "cmux" } as never,
      ],
      {},
      t as never,
    );
    expect(rows.some((r) => r.id === "command:cmux:resume")).toBe(true);
    expect(rows.some((r) => r.id.includes(":help"))).toBe(false);
    const hits = searchHelp(rows, " /resume ");
    expect(hits.length).toBe(1);
    expect(hits[0]!.title).toBe("/resume");
  });

  test("settings/harnesses accountRows, accountsFor, and planName", () => {
    const state = {
      harnesses: [
        { id: "claude", kind: "claude-stdio" },
        { id: "claude-custom", kind: "claude-stdio" },
        { id: "codex", kind: "codex" },
      ],
      accounts: [
        { id: "a2", family: "codex", builtin: false },
        { id: "a1", family: "codex", builtin: true },
        { id: "c1", family: "claude", builtin: true },
      ],
    } as never;
    expect([...accountRows(state).entries()]).toEqual([
      ["claude", "claude"],
      ["codex", "codex"],
    ]);
    expect(accountsFor(state, "codex")?.map((a) => a.id)).toEqual(["a1", "a2"]);
    expect(planName("codex", "plus")).toBe("ChatGPT Plus");
    expect(planName("codex", "some_new_plan")).toBe("ChatGPT Some New Plan");
    expect(planName("claude", "claude_custom_tier")).toBe("Claude Custom Tier");
  });

  test("folderlessCloud mirror checks, own folder, and single-pass chatFolderChoices", () => {
    expect(isCloudMirrorFolder("/home/cmux/chats/folders/s1/repo")).toBe(true);
    expect(chatOwnFolder("/home/cmux/work/api///", true)).toBe("/home/cmux/work/api");
    expect(chatOwnFolder("/home/cmux/chats/s1", true)).toBeUndefined();
    expect(startedCloudFolderName("/home/cmux/chats/s1/", { cloud: true, started: true })).toBe("s1");
    const choices = chatFolderChoices({
      listed: [{ id: "/home/cmux/work/a" }, { id: "/home/cmux/chats/s1" }],
      known: [{ id: "/home/cmux/work/a" }, { id: "/home/cmux/work/b" }, { id: "/home/cmux/chats/folders/s1/x" }],
      cloudMachine: true,
    });
    expect(choices.map((c) => c.id)).toEqual(["/home/cmux/work/a", "/home/cmux/work/b"]);
  });

  test("changelog/notesCheck dedupeDefects and cardItems", () => {
    const deduped = dedupeDefects([
      { kind: "bead", where: "notes", text: "cx-abc" },
      { kind: "bead", where: "notes", text: "cx-abc" },
      { kind: "truncated", where: "notes", text: "cut…" },
    ]);
    expect(deduped.length).toBe(2);
    const items = cardItems(
      {
        version: "1.0",
        build: "1",
        date: "2026-12-28",
        highlights: [{ id: "h1", title: "Fast rendering", body: "First line\r\nSecond line" }],
      } as never,
      "en",
    );
    expect(items[0]?.summary).toBe("First line");
  });
});
