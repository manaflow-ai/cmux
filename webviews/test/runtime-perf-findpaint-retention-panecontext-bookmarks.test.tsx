// l10n-allow-file: unit test fixtures for runtime perf wave #2bc.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import {
  folderUsedAt,
  forgetAddedRepos,
  readAddedRepos,
  rememberAddedRepo,
  seedAddedRepos,
  setFolderUseTimes,
} from "../src/agent-session/acpmux/addedRepos";
import { prepareAnnotationAttachments } from "../src/agent-session/acpmux/annotations/annotationAttachments";
import { EffortPicker } from "../src/agent-session/acpmux/EffortPicker";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { selectPostOnboardingRows } from "../src/agent-session/acpmux/newtab/postOnboardingAgentsModel";
import { workingURLs } from "../src/agent-session/acpmux/paneContext";
import { ChatViewParked } from "../src/agent-session/acpmux/pickerOpeners";
import { markSeq, promptSeq } from "../src/agent-session/acpmux/threadMinimap/bookmarks";
import { dayKey, sameDay } from "../src/pages/changelog/journalDays";
import { CloudErrors, type CloudMachine } from "../src/pages/cloud/ops";
import { capOffer, oldestPaused } from "../src/pages/cloud/retention";
import { pageError } from "../src/pages/shared/pageClient";
import { keepUnchangedLinks, shareDate, sharedLinkRows } from "../src/pages/settings/sharedLinks";
import { clearAdaptiveFind, paintAdaptiveFind, releaseAdaptiveFind } from "../src/ui/findPaint";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";
const hex = (digits: string) => `#${digits}`;

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'>hello world</div></body></html>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    MutationObserver: dom.window.MutationObserver,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved: Array<[string, boolean, unknown]> = [];
  for (const key of Object.keys(replacements)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = replacements[key];
  }
  return { dom, scope, saved };
}

let activeDom: ReturnType<typeof makeDom> | undefined;
let cleanupExtra: (() => void) | undefined;

afterEach(async () => {
  cleanupExtra?.();
  cleanupExtra = undefined;
  forgetAddedRepos();
  setFolderUseTimes(() => undefined);
  if (!activeDom) return;
  const { dom, scope, saved } = activeDom;
  activeDom = undefined;
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMutations() {
  await Promise.resolve();
  await Promise.resolve();
}

describe("findPaint parked-tab theme repaint deferral", () => {
  test("defers cmux-theme repaint while parked, cancels queued rAF on hide, and catches up on reveal", async () => {
    activeDom = makeDom();
    const { dom, scope } = activeDom;
    const savedCss = ["CSS" in scope, scope.CSS] as const;
    const savedHighlight = ["Highlight" in scope, scope.Highlight] as const;
    const savedSheet = ["CSSStyleSheet" in scope, scope.CSSStyleSheet] as const;
    const registry = new Map<string, unknown>();
    scope.CSS = { highlights: registry };
    scope.Highlight = class {
      priority = 0;
      ranges: Range[];
      constructor(...ranges: Range[]) {
        this.ranges = ranges;
      }
    };
    scope.CSSStyleSheet = class {
      css = "";
      replaceSync(text: string) {
        this.css = text;
      }
    };
    Object.defineProperty(dom.window.document, "adoptedStyleSheets", {
      value: [],
      writable: true,
      configurable: true,
    });

    let nextFrame = 1;
    const queued = new Map<number, FrameRequestCallback>();
    let cancelled = 0;
    dom.window.requestAnimationFrame = (cb) => {
      const id = nextFrame++;
      queued.set(id, cb);
      return id;
    };
    dom.window.cancelAnimationFrame = (id) => {
      if (queued.delete(id)) cancelled += 1;
    };

    cleanupExtra = () => {
      releaseAdaptiveFind("test-find");
      if (savedCss[0]) scope.CSS = savedCss[1];
      else delete scope.CSS;
      if (savedHighlight[0]) scope.Highlight = savedHighlight[1];
      else delete scope.Highlight;
      if (savedSheet[0]) scope.CSSStyleSheet = savedSheet[1];
      else delete scope.CSSStyleSheet;
    };

    const textNode = dom.window.document.getElementById("root")!.firstChild!;
    const range = dom.window.document.createRange();
    range.setStart(textNode, 0);
    range.setEnd(textNode, 5);
    const colors = { match: hex("ffcc00"), current: hex("ff9900"), currentInk: hex("000000") };

    paintAdaptiveFind(dom.window.document, "test-find", colors, [range], [range]);
    expect(registry.size).toBeGreaterThan(0);
    expect(queued.size).toBe(0);

    // 1. Park tab, dispatch cmux-theme: zero rAF queued while hidden.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();
    dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
    expect(queued.size).toBe(0);

    // 2. Reveal tab: schedules one catch-up rAF.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
    await flushMutations();
    expect(queued.size).toBe(1);

    // 3. Hide while that rAF is queued: cancels it immediately.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();
    expect(queued.size).toBe(0);
    expect(cancelled).toBe(1);

    // 4. Clear adaptive find while hidden, then reveal: no spurious rAF queued.
    clearAdaptiveFind("test-find");
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
    await flushMutations();
    expect(queued.size).toBe(0);
  });
});

describe("cloud retention min-scan parity", () => {
  test("oldestPaused and capOffer pauseOffer pick minimum without sorting and preserve tie order", () => {
    const base: CloudMachine = {
      id: "m0",
      name: "M0",
      status: "paused",
      host: "h",
      created_at: 100,
      last_active_at: 200,
      classic: false,
      keep: false,
    } as unknown as CloudMachine;
    const machines: CloudMachine[] = [
      { ...base, id: "m1", name: "M1", last_active_at: 500, created_at: 10 },
      { ...base, id: "m2", name: "M2", last_active_at: 100, created_at: 50 },
      { ...base, id: "m3", name: "M3", last_active_at: 100, created_at: 20 },
      { ...base, id: "m4", name: "M4", last_active_at: 50, keep: true },
    ];
    expect(oldestPaused(machines)?.id).toBe("m3");

    const err = pageError(CloudErrors.quotaExceeded, "limit reached", false, {
      busy: [
        { machine: "m1", last_active_at: 300 },
        { machine: "m2", last_active_at: 100 },
        { machine: "m3", last_active_at: 100 },
      ],
    });
    expect(capOffer(err, machines)).toEqual({ kind: "pause", machine: "m2", name: "M2" });
  });
});

describe("postOnboardingAgentsModel, addedRepos, paneContext, journalDays, sharedLinks, bookmarks, attachments, EffortPicker", () => {
  test("selectPostOnboardingRows dedupes profiles, injects antigravity, and ranks cleanly", () => {
    const rows = [
      { harness: "codex-acp", name: "Codex", status: "signIn" as const },
      { harness: "codex", name: "Codex", status: "ready" as const },
      { harness: "claude", name: "Claude", status: "ready" as const },
      { harness: "gemini", name: "Gemini", status: "ready" as const },
      { harness: "extra-1", name: "Extra", status: "notInstalled" as const, install: "brew install x" },
    ];
    const selected = selectPostOnboardingRows(rows as never, false, undefined, true);
    expect(selected.map((r) => r.harness)).toEqual(["claude", "codex", "antigravity", "extra-1"]);
  });

  test("addedRepos dedupes case-insensitively and strips trailing slashes on folderUsedAt", () => {
    activeDom = makeDom();
    rememberAddedRepo({ fullName: "Org/Repo", private: false }, 100);
    seedAddedRepos([
      { fullName: "org/repo", private: true, at: 200 },
      { fullName: "org/older", private: false, at: 50 },
    ]);
    expect(readAddedRepos()).toEqual([
      { fullName: "org/repo", private: true, at: 200 },
      { fullName: "org/older", private: false, at: 50 },
    ]);
    let seenFolder = "";
    setFolderUseTimes((folder) => {
      seenFolder = folder;
      return 42;
    });
    expect(folderUsedAt("/tmp/project///")).toBe(42);
    expect(seenFolder).toBe("/tmp/project");
  });

  test("workingURLs ranks dev servers over PR links and exits early once limit dev servers are found", () => {
    let oldRowReads = 0;
    const oldRow = {
      id: "old",
      kind: "assistant",
      get text() {
        oldRowReads += 1;
        return "http://localhost:9999";
      },
    } as unknown as AcpmuxRow;
    const rows: AcpmuxRow[] = [
      oldRow,
      { id: "r1", kind: "assistant", text: "See https://github.com/org/repo/pull/9." } as unknown as AcpmuxRow,
      {
        id: "r2",
        kind: "assistant",
        text: "Running at http://0.0.0.0:3000 and http://localhost:5173!",
      } as unknown as AcpmuxRow,
    ];
    expect(workingURLs(rows, 2)).toEqual(["http://localhost:5173/", "http://localhost:3000/"]);
    expect(oldRowReads).toBe(0);
    expect(workingURLs(rows, 3)).toEqual([
      "http://localhost:5173/",
      "http://localhost:3000/",
      "http://localhost:9999/",
    ]);
  });

  test("sharedLinks filters live shares in one pass, preserves unchanged refs, and formats same-day dates", () => {
    const now = new Date(2026, 11, 28, 12, 0, 0).getTime();
    const rows = sharedLinkRows(
      {
        available: true,
        titles: { "1": "  My Chat  " },
        shares: [
          {
            share_id: "s1",
            surface: 1,
            state: "active",
            created_at: now - 1000,
            expires_at: now + 60_000,
            invitees: [{ state: "invited" }, { state: "accepted" }],
            guests: [
              { state: "active", account: "ada", name: "Ada" },
              { state: "left", name: "Bob" },
            ],
          },
          {
            share_id: "s2",
            surface: 2,
            state: "active",
            created_at: now - 500,
            expires_at: now - 1,
            invitees: [],
            guests: [],
          },
        ],
      } as never,
      now,
    );
    expect(rows.length).toBe(1);
    expect(rows[0]).toMatchObject({ id: "s1", chat: "My Chat", kind: "people", invited: 1, guests: ["ada"] });
    const kept = keepUnchangedLinks(rows, [{ ...rows[0]!, guests: ["ada"] }]);
    expect(kept[0]).toBe(rows[0]);
    expect(shareDate(now - 60_000, now, "en-US")).not.toBe(shareDate(now - 86_400_000 * 3, now, "en-US"));
  });

  test("journalDays helpers, bookmark seq parsers, annotation MIME lookup, and parked EffortPicker", async () => {
    const s = { current: "b1", loaded: { b1: true }, unavailable: {} } as never;
    const builds = [{ build: "b1" }] as never;
    expect(dayKey({ day: "2026-12-28", builds })).toBe("2026-12-28b1");
    expect(sameDay({ s, builds }, { s, builds })).toBe(true);

    expect(promptSeq("user-42")).toBe(42);
    expect(promptSeq("user-0")).toBeUndefined();
    expect(markSeq("user-12:inbox:t:1")).toBe(12);
    expect(markSeq("summary-7")).toBe(7);

    const videoFile = new File(["data"], "clip.MKV", { type: "" });
    const res = await prepareAnnotationAttachments([videoFile], {
      kind: "drop",
      takesImages: true,
      localPaths: async () => [{ path: "/tmp/clip.MKV", folder: false }],
      ask: async () => undefined,
    });
    expect(res.attachments[0]?.mimeType).toBe("video/x-matroska");

    activeDom = makeDom();
    const { dom } = activeDom;
    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    await act(async () => {
      root.render(
        <ChatViewParked.Provider value={true}>
          <EffortPicker
            label="effort"
            efforts={[
              { id: "default", name: "Default" },
              { id: "low", name: "Low" },
              { id: "high", name: "High", recommended: true },
            ]}
            current="high"
            onPick={() => {}}
          />
        </ChatViewParked.Provider>,
      );
    });
    expect(container.textContent).toContain("High");
    await act(async () => {
      root.unmount();
    });
  });
});
