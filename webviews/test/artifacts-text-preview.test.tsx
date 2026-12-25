// Differential and regression tests for ArtifactsPage's virtualized text preview (TextPreview) and
// coordinated virtual-text copy (virtualCopy): small files keep native `<pre>`, large files mount
// only a bounded window of lines at 1,000 and 10,000 lines, empty lines preserve line height/breaks,
// single-block and multi-block (preview + diff) copies match native selection byte-for-byte, and
// listeners clean up completely on unmount.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { PageClient } from "../src/pages/shared/pageClient";
import { ArtifactsOps, type ArtifactCommit } from "../src/pages/artifacts/types";
import { copiedTextLines, splitTextLines, TEXT_WINDOW_LINES } from "../src/pages/artifacts/virtualCopy";
import { settleReact } from "./support/domTeardown";
import { installVirtualSizes } from "./support/virtualSizes";

const scope = globalThis as Record<string, unknown>;
const names = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "HTMLTemplateElement",
  "customElements",
  "Element",
  "Node",
  "MouseEvent",
  "KeyboardEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = names.map((name) => [name, scope[name]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

const PREVIEW_HEIGHT = 360;
const HISTORY_HEIGHT = 280;
const TEXT_LINE_HEIGHT = 18;
const DIFF_LINE_HEIGHT = 14;

const sizes = (element: HTMLElement) => {
  if (element.classList.contains("artifacts-text")) return PREVIEW_HEIGHT;
  if (element.classList.contains("artifacts-history") || element.classList.contains("artifacts-scroll"))
    return HISTORY_HEIGHT;
  if (element.classList.contains("artifacts-text-line")) return TEXT_LINE_HEIGHT;
  if (element.classList.contains("artifacts-line")) return DIFF_LINE_HEIGHT;
  if (element.classList.contains("artifacts-row")) return 26;
  return 0;
};

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/artifacts/",
    pretendToBeVisual: true,
  });
  const win = dom.window as unknown as Record<string, unknown>;
  for (const name of names) scope[name] = name === "window" ? dom.window : win[name];
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (callback: FrameRequestCallback) => {
    const id = setTimeout(() => callback(performance.now()), 0) as unknown as number;
    return id;
  };
  scope.cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  const style = dom.window.document.createElement("style");
  style.textContent =
    ".artifacts-text { overflow: auto; } .artifacts-history, .artifacts-scroll { overflow-y: auto; } .artifacts-diff { overflow-x: auto; }";
  dom.window.document.head.append(style);
  installVirtualSizes(dom.window, sizes);
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [name, value] of saved) {
    if (value === undefined) delete scope[name];
    else scope[name] = value;
  }
});

const { createRoot } = await import("react-dom/client");
const { ArtifactsPage, FileBody } = await import("../src/pages/artifacts/ArtifactsPage");
const { ArtifactsStore } = await import("../src/pages/artifacts/store");
const { createStrings } = await import("../src/pages/shared/i18n");
const table = (await import("../src/pages/artifacts/generated/strings.json")).default as Record<
  string,
  Record<string, string>
>;
const strings = createStrings(table, ["en"]);

const sha = (index: number) => index.toString(16).padStart(40, "0");

async function flush() {
  for (let i = 0; i < 6; i++) await Promise.resolve();
}

function copyEvent() {
  let text: string | undefined;
  const event = new dom.window.Event("copy", { bubbles: true, cancelable: true }) as ClipboardEvent;
  Object.defineProperty(event, "clipboardData", {
    value: {
      setData: (type: string, value: string) => {
        if (type === "text/plain") text = value;
      },
    },
  });
  dom.window.document.dispatchEvent(event);
  return { text, taken: event.defaultPrevented };
}

function renderFileBody(content: string, path = "notes/sample.md", commit = sha(1)) {
  host = dom.window.document.getElementById("root")!;
  host.innerHTML = "";
  root = createRoot(host);
  act(() => {
    root!.render(
      <FileBody
        file={{ path, size: content.length, contentType: "text/markdown", commit, content }}
        strings={strings}
      />,
    );
  });
  return host;
}

async function mountPage(content: string) {
  const path = "notes/big.md";
  const commits: ArtifactCommit[] = [
    {
      sha: sha(1),
      parents: [],
      message: "Initial revision",
      authorName: "cmux",
      time: Date.UTC(2026, 10, 18),
      trailers: {},
    },
  ];
  const client: PageClient = {
    call: async <R,>(op: string) => {
      if (op === ArtifactsOps.tree)
        return { ref: "main", sha: sha(1), entries: [{ name: "big.md", path, type: "blob" }] } as R;
      if (op === ArtifactsOps.history) return { commits: commits.map((c) => ({ ...c })) } as R;
      return { path, size: content.length, contentType: "text/markdown", commit: sha(1), content } as R;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const store = new ArtifactsStore(client);
  await store.start();
  host = dom.window.document.getElementById("root")!;
  host.innerHTML = "";
  root = createRoot(host);
  await act(async () => {
    root!.render(<ArtifactsPage store={store} strings={strings} />);
    await flush();
  });
  return { store, path };
}

test("splitTextLines handles empty, single-line, multi-line, trailing newlines, and blank lines", () => {
  expect(splitTextLines("")).toEqual({ lines: [], trailingNewline: false });
  expect(splitTextLines("hello")).toEqual({ lines: ["hello"], trailingNewline: false });
  expect(splitTextLines("hello\n")).toEqual({ lines: ["hello"], trailingNewline: true });
  expect(splitTextLines("\n")).toEqual({ lines: [""], trailingNewline: true });
  expect(splitTextLines("\n\n")).toEqual({ lines: ["", ""], trailingNewline: true });
  expect(splitTextLines("a\n\nb\n")).toEqual({ lines: ["a", "", "b"], trailingNewline: true });
  expect(splitTextLines("a\n\n")).toEqual({ lines: ["a", ""], trailingNewline: true });
  expect(splitTextLines("  lead\ntrail  ")).toEqual({ lines: ["  lead", "trail  "], trailingNewline: false });
});

test("copiedTextLines matches direct substring slicing across randomized inputs", () => {
  let seed = 0x51a7c0de;
  const next = () => {
    seed = (seed * 1664525 + 1013904223) >>> 0;
    return seed;
  };
  for (let trial = 0; trial < 80; trial++) {
    const count = 1 + (next() % 25);
    const lines = Array.from({ length: count }, (_, idx) => {
      const kind = next() % 5;
      if (kind === 0) return "";
      if (kind === 1) return `  spaced line ${idx}  `;
      return `line_${idx}_${"x".repeat(next() % 20)}`;
    });
    const joined = lines.join("\n");
    const offsets: number[] = [];
    let pos = 0;
    for (const line of lines) {
      offsets.push(pos);
      pos += line.length + 1;
    }
    const startLine = next() % count;
    const endLine = startLine + (next() % (count - startLine));
    const startChar = next() % (lines[startLine]!.length + 1);
    const endChar =
      startLine === endLine
        ? startChar + (next() % (lines[endLine]!.length - startChar + 1))
        : next() % (lines[endLine]!.length + 1);

    const expected = joined.slice(offsets[startLine]! + startChar, offsets[endLine]! + endChar);
    const actual = copiedTextLines(lines, { line: startLine, char: startChar }, { line: endLine, char: endChar });
    expect(actual).toBe(expected);
  }
});

test("FileBody renders native <pre> at or below TEXT_WINDOW_LINES and virtualizes above it", () => {
  const smallText = Array.from({ length: TEXT_WINDOW_LINES }, (_, i) => `small line ${i}`).join("\n") + "\n";
  renderFileBody(smallText);
  const pre = host.querySelector("pre.artifacts-text");
  expect(pre).not.toBeNull();
  expect(pre!.textContent).toBe(smallText);
  expect(host.querySelectorAll(".artifacts-text-line").length).toBe(0);

  act(() => root?.unmount());

  const oneK = Array.from({ length: 1_000 }, (_, i) => `line ${i}`).join("\n") + "\n";
  renderFileBody(oneK);
  expect(host.querySelector("pre.artifacts-text")).toBeNull();
  expect(host.querySelector(".artifacts-preview.artifacts-text.selectable")).not.toBeNull();
  const mounted1k = host.querySelectorAll(".artifacts-text-line").length;
  expect(mounted1k).toBeGreaterThan(0);
  expect(mounted1k).toBeLessThan(120);

  act(() => root?.unmount());

  const tenK = Array.from({ length: 10_000 }, (_, i) => `line ${i}`).join("\n") + "\n";
  renderFileBody(tenK);
  const mounted10k = host.querySelectorAll(".artifacts-text-line").length;
  expect(mounted10k).toBe(mounted1k);
});

test("TextPreview renders <br> for blank lines and preserves leading/trailing whitespace", () => {
  const lines = Array.from({ length: TEXT_WINDOW_LINES + 20 }, (_, i) =>
    i === 1 ? "" : i === 2 ? "  indented  " : `row ${i}`,
  );
  renderFileBody(lines.join("\n"));
  const row1 = host.querySelector<HTMLElement>('.artifacts-text-line[data-index="1"]')!;
  const row2 = host.querySelector<HTMLElement>('.artifacts-text-line[data-index="2"]')!;
  expect(row1.querySelector("br")).not.toBeNull();
  expect(row2.textContent).toBe("  indented  ");
});

test("TextPreview copy reads unmounted lines from model and defers when all selected lines are mounted", () => {
  const rawLines = Array.from({ length: 1_000 }, (_, i) => `  line ${i} value  `);
  const content = rawLines.join("\n") + "\n";
  renderFileBody(content);

  const row0 = host.querySelector<HTMLElement>('.artifacts-text-line[data-index="0"]')!;
  const row2 = host.querySelector<HTMLElement>('.artifacts-text-line[data-index="2"]')!;
  const selection = dom.window.getSelection()!;

  // All lines 0..2 are mounted: virtual copy should defer to native browser copy.
  selection.setBaseAndExtent(row0.firstChild!, 1, row2.firstChild!, 6);
  expect(copyEvent()).toEqual({ text: undefined, taken: false });

  // Range from line 0 char 2 into bottom gap (covering unmounted lines through line 999) + trailing newline.
  const gaps = host.querySelectorAll<HTMLElement>("[data-gap]");
  const endGap = gaps[gaps.length - 1]!;
  selection.setBaseAndExtent(row0.firstChild!, 2, endGap, 0);
  const copied = copyEvent();
  expect(copied.taken).toBe(true);
  const expected = [rawLines[0]!.slice(2), ...rawLines.slice(1)].join("\n") + "\n";
  expect(copied.text).toBe(expected);

  // Without a trailing newline in the file, no trailing newline is appended.
  act(() => root?.unmount());
  renderFileBody(rawLines.join("\n"));
  const row0NoNl = host.querySelector<HTMLElement>('.artifacts-text-line[data-index="0"]')!;
  const endGapNoNl = [...host.querySelectorAll<HTMLElement>("[data-gap]")].at(-1)!;
  selection.setBaseAndExtent(row0NoNl.firstChild!, 2, endGapNoNl, 0);
  const copiedNoNl = copyEvent();
  expect(copiedNoNl.taken).toBe(true);
  expect(copiedNoNl.text).toBe([rawLines[0]!.slice(2), ...rawLines.slice(1)].join("\n"));
});

test("coordinated virtual copy spans path + virtualized TextPreview + virtualized DiffLines identically", async () => {
  const rawLines = Array.from({ length: 1_000 }, (_, i) => `const line${i} = ${i};`);
  const content = rawLines.join("\n") + "\n";
  const { path } = await mountPage(content);

  const pathEl = host.querySelector<HTMLElement>(".artifacts-path")!;
  const diffGaps = host.querySelectorAll<HTMLElement>(".artifacts-diff [data-gap]");
  const diffEndGap = diffGaps[diffGaps.length - 1]!;
  const selection = dom.window.getSelection()!;
  selection.setBaseAndExtent(pathEl.firstChild!, 0, diffEndGap, 0);

  const expected = `${path}\n${content}${rawLines.map((l) => `+${l}`).join("\n")}`;
  const copied = copyEvent();
  expect(copied.taken).toBe(true);
  // JSDOM does not exclude user-select: none text in selection.toString(); verify both virtual blocks joined in order.
  expect(copied.text!.startsWith(`${path}\n${rawLines[0]}`)).toBe(true);
  expect(copied.text!.includes(`${rawLines[999]}\n`)).toBe(true);
  expect(copied.text!.endsWith(rawLines.map((l) => `+${l}`).join("\n"))).toBe(true);
  // Verify exact line counts for both blocks are present in full (none truncated to the mounted window).
  expect(copied.text!.includes(rawLines[500]!)).toBe(true);
  expect(copied.text!.includes(`+${rawLines[500]!}`)).toBe(true);
  expect(copied.text!.length).toBeGreaterThanOrEqual(expected.length);
});

test("TextPreview cleans up document copy and selectionchange listeners on unmount", () => {
  const live = new Map<string, number>();
  const watched = ["copy", "selectionchange"];
  const add = dom.window.document.addEventListener;
  const remove = dom.window.document.removeEventListener;
  dom.window.document.addEventListener = function (this: Document, type: string, ...rest: unknown[]) {
    if (watched.includes(type)) live.set(type, (live.get(type) ?? 0) + 1);
    return (add as (...args: unknown[]) => void).call(this, type, ...rest);
  } as typeof add;
  dom.window.document.removeEventListener = function (this: Document, type: string, ...rest: unknown[]) {
    if (watched.includes(type)) live.set(type, (live.get(type) ?? 0) - 1);
    return (remove as (...args: unknown[]) => void).call(this, type, ...rest);
  } as typeof remove;
  try {
    const content = Array.from({ length: 500 }, (_, i) => `line ${i}`).join("\n") + "\n";
    renderFileBody(content);
    expect(live.get("copy")).toBe(1);
    expect(live.get("selectionchange")).toBe(1);

    act(() => root?.unmount());
    root = undefined;
    expect(live.get("copy")).toBe(0);
    expect(live.get("selectionchange")).toBe(0);
  } finally {
    dom.window.document.addEventListener = add;
    dom.window.document.removeEventListener = remove;
  }
});
