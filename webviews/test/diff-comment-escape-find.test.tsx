// Escape inside an inline CommentComposer cancels only the composer (leaving an open Find Bar
// open), IME composition ignores Escape and Cmd+Enter, and rapid Find next/previous steps advance
// through consecutive matches without waiting for an intermediate effect commit.
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import type { Root } from "react-dom/client";
import { CommentComposer } from "../src/comments/CommentComposer";
import { resolveCommentLabels } from "../src/comments/labels";
import type { DiffItem } from "../src/diff-stream";
import { useDiffFind, type DiffFindController } from "../src/find/useDiffFind";
import { useFindKeyboard } from "../src/find/useFindKeyboard";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "KeyboardEvent",
  "Event",
  "customElements",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    Node: window.Node,
    Element: window.Element,
    HTMLElement: window.HTMLElement,
    KeyboardEvent: window.KeyboardEvent,
    Event: window.Event,
    customElements: window.customElements,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

beforeEach(() => {
  act(() => root?.unmount());
  root = undefined;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

test("Escape cancels CommentComposer inside #viewer without closing an open Find Bar, while Escape outside composer closes Find Bar", async () => {
  const { createRoot } = await import("react-dom/client");
  const labels = resolveCommentLabels(null);
  let cancelled = 0;
  let savedMessages: string[] = [];
  let closedFind = 0;

  function Harness({ composerOpen }: { composerOpen: boolean }) {
    const bridgeRef = useRef({
      open: true,
      controller: {
        matches: [],
        activeIndex: 0,
        activeMatch: null,
        setQuery: () => undefined,
        goToNext: () => undefined,
        goToPrevious: () => undefined,
        closeFind: () => {
          closedFind += 1;
        },
        findBarRef: () => undefined,
      } as DiffFindController,
    });
    useFindKeyboard(() => undefined, bridgeRef);
    return (
      <div id="viewer">
        <div id="viewer-code">code</div>
        {composerOpen ? (
          <CommentComposer
            initialMessage="draft text"
            labels={labels}
            onCancel={() => {
              cancelled += 1;
            }}
            onSave={(msg) => {
              savedMessages.push(msg);
            }}
          />
        ) : null}
      </div>
    );
  }

  root = createRoot(host);
  act(() => root!.render(<Harness composerOpen={true} />));

  const textarea = host.querySelector<HTMLTextAreaElement>(".comment-composer-input")!;
  expect(textarea).not.toBeNull();

  // During IME composition, neither Escape nor Cmd+Enter triggers cancel/save.
  const composingEsc = new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  Object.defineProperty(composingEsc, "isComposing", { value: true });
  act(() => {
    textarea.dispatchEvent(composingEsc);
  });
  const composingSave = new window.KeyboardEvent("keydown", {
    key: "Enter",
    metaKey: true,
    bubbles: true,
    cancelable: true,
  });
  Object.defineProperty(composingSave, "isComposing", { value: true });
  act(() => {
    textarea.dispatchEvent(composingSave);
  });
  expect(cancelled).toBe(0);
  expect(savedMessages).toEqual([]);
  expect(closedFind).toBe(0);

  // Plain Escape inside CommentComposer cancels the composer and leaves Find Bar open.
  const escInComposer = new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  act(() => {
    textarea.dispatchEvent(escInComposer);
  });
  expect(cancelled).toBe(1);
  expect(closedFind).toBe(0);

  // Escape inside #viewer outside .comment-composer still closes Find Bar.
  const viewerCode = host.querySelector<HTMLElement>("#viewer-code")!;
  const escInViewer = new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  act(() => {
    viewerCode.dispatchEvent(escInViewer);
  });
  expect(closedFind).toBe(1);
});

test("rapid back-to-back goToNext and goToPrevious calls in useDiffFind step through consecutive matches", async () => {
  const { createRoot } = await import("react-dom/client");
  const item = {
    id: "a.ts",
    fileDiff: {
      name: "a.ts",
      prevName: "a.ts",
      type: "change",
      additionLines: ["needle 1\n", "needle 2\n", "needle 3\n"],
      deletionLines: [],
      hunks: [
        {
          additionStart: 1,
          additionLineIndex: 0,
          deletionStart: 1,
          deletionLineIndex: 0,
          hunkContent: [{ type: "change", deletions: 0, additions: 3 }],
        },
      ],
    },
  } as unknown as DiffItem;

  const scrolledLines: number[] = [];
  let controller!: DiffFindController;
  function Probe() {
    const codeViewRef = useRef({
      scrollTo: (req: { lineNumber: number }) => {
        scrolledLines.push(req.lineNumber);
      },
      getInstance: () => null,
    });
    const viewerContainerRef = useRef<HTMLDivElement | null>(null);
    controller = useDiffFind({
      items: [item],
      open: true,
      query: "needle",
      dispatch: () => undefined,
      codeViewRef: codeViewRef as never,
      viewerContainerRef,
      revealItem: () => undefined,
    });
    return null;
  }

  root = createRoot(host);
  act(() => root!.render(<Probe />));
  expect(controller.matches).toHaveLength(3);
  expect(controller.activeIndex).toBe(0);
  scrolledLines.length = 0;

  // Two rapid goToNext calls within the same batch must step 0 -> 1 -> 2, not 0 -> 1 -> 1.
  act(() => {
    controller.goToNext();
    controller.goToNext();
  });
  expect(scrolledLines).toEqual([2, 3]);
  expect(controller.activeIndex).toBe(2);

  // Two rapid goToPrevious calls step 2 -> 1 -> 0.
  scrolledLines.length = 0;
  act(() => {
    controller.goToPrevious();
    controller.goToPrevious();
  });
  expect(scrolledLines).toEqual([2, 1]);
  expect(controller.activeIndex).toBe(0);
});
