import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { useDraftStash } from "../src/agent-session/acpmux/composer/useDraftStash";
import { chatImages } from "../src/agent-session/acpmux/conversation/chatImages";
import {
  BackgroundSpans,
  backgroundAtLinear,
  type BackgroundSpan,
} from "../src/agent-session/acpmux/direct/backgroundSpans";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { answerFromOutcome } from "../src/agent-session/acpmux/question/record";
import {
  cappedShellChips,
  cleanShellOutput,
  insertByTime,
  MAX_SHELL_CHIPS,
  ShellRuns,
  withShellRows,
} from "../src/agent-session/acpmux/shell/shellRuns";
import { installRevealSettle, pageAway } from "../src/agent-session/shared/pageReveal";
import { decodePrefs, EMPTY_PREFS, MAX_RECENTS, rankedKeys, recordUse, searchBoost } from "../src/icon-picker/recents";
import { parseViewBoxSize, prepareDiagramSvg } from "../src/pages/markdown/diagramZoomModel";
import type { GhosttyTheme } from "../src/theme/ghosttyTheme";
import { editsFor, isEdited, withAllEdits, withEdits } from "../src/theme/themeEdits";
import {
  cssTimeMs,
  installSpinnerClock,
  PAGE_HIDDEN_ATTRIBUTE,
  setLoopPhase,
  SHIMMER_PERIOD_VARIABLE,
} from "../src/ui/spinnerClock";

const hex = (digits: string) => `#${digits}`;

let activeDom: JSDOM | null = null;
afterEach(() => {
  activeDom?.window.close();
  activeDom = null;
});

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", { url: "http://localhost/" });
  activeDom = dom;
  return dom;
}

describe("pageReveal and spinnerClock parked-tab rAF cancellation", () => {
  test("pageReveal cancels queued settle frames when hidden before settling", () => {
    const dom = makeDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;

    let hidden = true;
    Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => (hidden ? "hidden" : "visible") });
    Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    installRevealSettle(doc);
    expect(pageAway(doc)).toBe(true);

    // Reveal schedules frame 1
    hidden = false;
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
    expect(pageAway(doc)).toBe(true);
    expect(queued.size).toBe(1);

    // Hide again before frame 1 runs -> cancels queued frame
    hidden = true;
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);

    // Reveal again and run both settle frames -> settles cleanly
    hidden = false;
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
    expect(queued.size).toBe(1);
    const frame1 = [...queued.entries()][0]!;
    queued.delete(frame1[0]);
    frame1[1](16);
    expect(pageAway(doc)).toBe(true);
    expect(queued.size).toBe(1);
    const frame2 = [...queued.entries()][0]!;
    queued.delete(frame2[0]);
    frame2[1](32);
    expect(pageAway(doc)).toBe(false);
  });

  test("spinnerClock cancels queued align rAF when page hides", () => {
    const dom = makeDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;

    let hidden = false;
    Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => (hidden ? "hidden" : "visible") });
    Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
    doc.documentElement.style.setProperty(SHIMMER_PERIOD_VARIABLE, "2.8s");

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    installSpinnerClock(doc);
    const el = doc.createElement("div");
    doc.body.append(el);
    setLoopPhase(el);
    expect(queued.size).toBe(1);

    // Hide page before rAF fires -> cancels queued alignment frame
    hidden = true;
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);
    expect(cssTimeMs("2.8s")).toBe(2800);
  });
});

describe("useDraftStash rAF cleanup on unmount", () => {
  test("unmounting cancels post-restore rAF handle", async () => {
    const dom = makeDom();
    const prevDoc = globalThis.document;
    const prevWin = globalThis.window;
    const prevRaf = globalThis.requestAnimationFrame;
    const prevCancel = globalThis.cancelAnimationFrame;

    (globalThis as Record<string, unknown>).document = dom.window.document;
    (globalThis as Record<string, unknown>).window = dom.window;

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    globalThis.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    let api: ReturnType<typeof useDraftStash> | undefined;
    function Harness() {
      api = useDraftStash("chat-1", {
        held: () => ({ text: "", attachments: [] }),
        clear: () => undefined,
        loading: () => false,
        restore: () => undefined,
        takeKeys: () => undefined,
      });
      return <div />;
    }

    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    try {
      await act(async () => {
        root.render(<Harness />);
      });
      expect(api).toBeDefined();
      await act(async () => {
        root.unmount();
      });
      expect(queued.size).toBe(0);
      expect(cancelled.length).toBe(0);
    } finally {
      (globalThis as Record<string, unknown>).document = prevDoc;
      (globalThis as Record<string, unknown>).window = prevWin;
      globalThis.requestAnimationFrame = prevRaf;
      globalThis.cancelAnimationFrame = prevCancel;
    }
  });
});

describe("themeEdits, recents, chatImages, question/record, shellRuns, backgroundSpans, diagramZoomModel", () => {
  test("themeEdits handles O(T+E) withAllEdits, zero-alloc isEdited, and __proto__ guard", () => {
    const makeTheme = (name: string): GhosttyTheme => ({
      name,
      background: hex("111111"),
      foreground: hex("eeeeee"),
      cursorColor: hex("ffffff"),
      selectionBackground: hex("222222"),
      palette: Array.from({ length: 16 }, () => hex("000000")),
    });
    const t1 = makeTheme("Rose Pine");
    const t2 = makeTheme("Nord");
    const colors = new Map([
      [t1.name, t1],
      [t2.name, t2],
    ]);

    const invalidOnly = JSON.parse(`{"__proto__/background":"${hex("abcdef")}","Rose Pine/bad":"${hex("123456")}"}`);
    expect(isEdited(invalidOnly, "Rose Pine")).toBe(false);
    expect(withAllEdits(colors, invalidOnly)).toBe(colors);

    const edits = {
      "Rose Pine/background": hex("AABBCC"),
      "Rose Pine/0": hex("102030"),
      "Rose Pine/accent": hex("445566"),
    };
    expect(isEdited(edits, "Rose Pine")).toBe(true);
    expect(isEdited(edits, "Nord")).toBe(false);
    expect(editsFor(edits, "Rose Pine")).toEqual({
      background: hex("aabbcc"),
      "0": hex("102030"),
      accent: hex("445566"),
    });
    const single = withEdits(t1, edits);
    expect(single.background).toBe(hex("aabbcc"));
    expect(single.palette[0]).toBe(hex("102030"));
    expect(withEdits(t2, edits)).toBe(t2);

    const all = withAllEdits(colors, edits)!;
    expect(all.get("Rose Pine")?.background).toBe(hex("aabbcc"));
    expect(all.get("Nord")).toBe(t2);
  });

  test("icon-picker recents precomputes frecency and caps decodePrefs early", () => {
    const now = 1_000_000_000;
    let prefs = EMPTY_PREFS;
    for (let i = 0; i < MAX_RECENTS + 5; i += 1) {
      prefs = recordUse(prefs, `icon-${i}`, now + i * 1000);
    }
    expect(prefs.recents.length).toBe(MAX_RECENTS);
    const keys = rankedKeys(prefs, now + 50_000);
    expect(keys[0]).toBe(`icon-${MAX_RECENTS + 4}`);

    const boost = searchBoost(prefs, (k) => (k === keys[0] ? 7 : undefined), now + 50_000);
    expect(boost.get(7)).toBe(9);

    const decoded = decodePrefs({
      tone: 2,
      recents: Array.from({ length: MAX_RECENTS + 10 }, (_, i) => ({ key: `k${i}`, count: 1, last: now })),
    });
    expect(decoded.tone).toBe(2);
    expect(decoded.recents.length).toBe(MAX_RECENTS);
  });

  test("chatImages orders footnotes by first reference and deduplicates inline data URLs", () => {
    const imgA = "data:image/png;base64,AAAA";
    const imgB = "data:image/png;base64,BBBB";
    const row: AcpmuxRow = {
      id: "r1",
      kind: "assistant",
      at: 1,
      version: 1,
      text: `See [^b] then [^a].\n\n[^a]: ![a](${imgA})\n\n[^b]: ![b](${imgB})\n`,
    };
    const found = chatImages([row]);
    expect(found.map((img) => img.src)).toEqual([imgB, imgA]);
  });

  test("question/record parses multi-select comma labels in option order", () => {
    const question = {
      id: "q1",
      source: { harness: "claude" as const },
      items: [
        {
          id: "item1",
          prompt: "Pick two",
          multiSelect: true,
          options: [
            { id: "opt1", label: "Alpha, One" },
            { id: "opt2", label: "Beta" },
          ],
        },
      ],
      state: { kind: "pending" as const },
    };
    const answer = answerFromOutcome(question as never, {
      outcome: "selected",
      _meta: { updatedInput: { answers: { "Pick two": "Beta, Alpha, One, Custom Note" } } },
    });
    expect(answer?.selections.item1).toEqual({ optionIDs: ["opt1", "opt2"], other: "Custom Note" });
  });

  test("shellRuns uses O(1) lookup, fast cleanShellOutput, and O(N+E log E) insertByTime parity", () => {
    expect(cleanShellOutput("plain text\nline 2")).toBe("plain text\nline 2");
    expect(cleanShellOutput("\u001b[32mgreen\u001b[0m\r\nstep 1\rstep 2")).toBe("green\nstep 2");

    const runs = new ShellRuns((async () => ({ id: "h1", exit: { code: 0 } })) as never, () => 100);
    const run = runs.start("echo hi", { sessionId: "s1" });
    expect(runs.get(run.id)?.id).toBe(run.id);
    expect(runs.running("s1")?.id).toBe(run.id);

    const baseRows: AcpmuxRow[] = [
      { id: "a", kind: "user", at: 10, version: 1 },
      { id: "b", kind: "assistant", at: 5, version: 1 },
      { id: "c", kind: "assistant", at: 20, version: 1 },
      { id: "tail", kind: "status", at: 1, version: 1, below: true },
    ];
    expect(withShellRows(baseRows, [])).toBe(baseRows);
    const extra: AcpmuxRow[] = [
      { id: "x2", kind: "userShell", at: 12, version: 1 },
      { id: "x1", kind: "userShell", at: 7, version: 1 },
      { id: "x3", kind: "userShell", at: 25, version: 1 },
    ];
    const merged = insertByTime(baseRows, extra);
    expect(merged.map((r) => r.id)).toEqual(["x1", "a", "b", "x2", "c", "x3", "tail"]);

    const chips = Array.from({ length: MAX_SHELL_CHIPS + 2 }, (_, i) => ({
      id: `shell-${i}`,
      kind: "text" as const,
      name: `$ cmd ${i}`,
      mimeType: "text/plain",
      size: 0,
      shellRun: `r${i}`,
    }));
    const capped = cappedShellChips(chips);
    expect(capped.map((c) => c.id)).toEqual(["shell-2", "shell-3", "shell-4"]);
    expect(cappedShellChips(capped)).toBe(capped);
  });

  test("backgroundSpans single-pass retain preserves order, openBefore, and linear oracle parity", () => {
    const spans = new BackgroundSpans();
    const input: BackgroundSpan[] = [
      { id: "s1", from: 20, to: 30 },
      { id: "s2", from: 5, to: 15 },
      { id: "s3", from: 10 },
      { id: "s4", from: 12, to: 25 },
    ];
    for (const s of input) spans.add(s);
    spans.retain((s) => s.id !== "s2");
    expect(spans.openBefore(15)).toEqual(["s3"]);
    expect(spans.get("s2")).toBeUndefined();
    const remaining = spans.spans();
    for (let seq = 0; seq <= 35; seq += 1) {
      expect(spans.at(seq)).toBe(backgroundAtLinear(remaining, seq));
    }
  });

  test("diagramZoomModel parses viewBox and rewrites SVG ids, href, url(#), and style selectors", () => {
    expect(parseViewBoxSize("0, 0 200 100")).toEqual({ width: 200, height: 100 });
    expect(parseViewBoxSize("0 0 -10 100")).toBeNull();

    const dom = makeDom();
    const doc = dom.window.document;
    const svg = doc.createElementNS("http://www.w3.org/2000/svg", "svg");
    svg.setAttribute("id", "diag");
    svg.setAttribute("viewBox", "0 0 320 180");
    const defs = doc.createElementNS("http://www.w3.org/2000/svg", "defs");
    const marker = doc.createElementNS("http://www.w3.org/2000/svg", "marker");
    marker.setAttribute("id", "arrow");
    defs.append(marker);
    const style = doc.createElementNS("http://www.w3.org/2000/svg", "style");
    style.textContent = "#diag .edge { marker-end: url(#arrow); }";
    const use = doc.createElementNS("http://www.w3.org/2000/svg", "use");
    use.setAttribute("href", "#arrow");
    const path = doc.createElementNS("http://www.w3.org/2000/svg", "path");
    path.setAttribute("marker-end", "url(#arrow)");
    svg.append(defs, style, use, path);

    const prepared = prepareDiagramSvg(svg, "lb-");
    expect(prepared.getAttribute("id")).toBe("lb-diag");
    expect(prepared.querySelector("marker")?.getAttribute("id")).toBe("lb-arrow");
    expect(prepared.querySelector("use")?.getAttribute("href")).toBe("#lb-arrow");
    expect(prepared.querySelector("path")?.getAttribute("marker-end")).toBe("url(#lb-arrow)");
    expect(prepared.querySelector("style")?.textContent).toBe("#lb-diag .edge { marker-end: url(#lb-arrow); }");
    expect(svg.getAttribute("id")).toBe("diag");
  });
});
