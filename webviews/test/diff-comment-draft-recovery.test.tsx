// Inline comment drafts survive background thread refreshes and overlapping in-flight saves,
// and switching repositories immediately clears the prior worktree's pull-request review target.
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { CommentDraft, DiffCommentRecord, DiffReviewTarget } from "../src/comments/types";
import type { DiffItem } from "../src/diff-stream";
import { createDiffViewerStatus } from "../src/status";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "customElements", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;
let bridgeHandler: (message: { method: string; params?: Record<string, unknown> }) => Promise<unknown>;

function makeItem(id = "item-1", name = "a.ts"): DiffItem {
  return {
    id,
    fileDiff: {
      name,
      prevName: name,
      type: "change",
      hunks: [
        {
          additionStart: 1,
          additionCount: 2,
          deletionStart: 1,
          deletionCount: 1,
          hunkContent: [{ type: "change", deletions: ["old"], additions: ["new 1", "new 2"] }],
        },
      ],
    },
  } as unknown as DiffItem;
}

function makeComment(id: string, overrides: Partial<DiffCommentRecord> = {}): DiffCommentRecord {
  return {
    id,
    filePath: "a.ts",
    side: "additions",
    startLine: 1,
    endLine: 1,
    lineText: "new 1",
    message: id,
    createdAt: "2026-12-01T00:00:00.000Z",
    updatedAt: "2026-12-01T00:00:00.000Z",
    ...overrides,
  };
}

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  (window as unknown as { webkit: unknown }).webkit = {
    messageHandlers: {
      cmuxDiffComments: {
        postMessage: (message: { method: string; params?: Record<string, unknown> }) => bridgeHandler(message),
      },
    },
  };
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    customElements: window.customElements,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

beforeEach(() => {
  act(() => root?.unmount());
  root = undefined;
  bridgeHandler = async () => ({ ok: true, value: { comments: [] } });
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

test("background refreshComments updates comments without wiping an open inline draft, and drops stale out-of-order replies", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useDiffComments } = await import("../src/diff-viewer/useDiffComments");
  const { initialAppState, reducer } = await import("../src/diff-viewer/state");

  let appState = reducer(initialAppState({ payload: {} } as never, createDiffViewerStatus("", { loading: false })), {
    type: "append-items",
    items: [makeItem()],
  });
  const latestState = { current: appState };
  const dispatch = (action: Parameters<typeof reducer>[1]) => {
    appState = reducer(appState, action);
    latestState.current = appState;
  };

  let releaseFirst!: (value: unknown) => void;
  let releaseSecond!: (value: unknown) => void;
  let listCalls = 0;
  bridgeHandler = (message) => {
    if (message.method === "comments.list") {
      listCalls += 1;
      if (listCalls === 1) {
        return new Promise((resolve) => {
          releaseFirst = resolve;
        });
      }
      return new Promise((resolve) => {
        releaseSecond = resolve;
      });
    }
    return Promise.resolve({ ok: true, value: null });
  };

  let hook!: ReturnType<typeof useDiffComments>;
  function Probe() {
    hook = useDiffComments({
      bridgeAvailable: true,
      canSend: true,
      commentsThreads: true,
      dispatch: dispatch as never,
      latestState: latestState as never,
      repoRoot: "/repo-a",
    });
    return null;
  }

  root = createRoot(host);
  act(() => root!.render(<Probe />));

  const draft: CommentDraft = { itemId: "item-1", side: "additions", startLine: 2, endLine: 2 };
  act(() => dispatch({ type: "set-draft", draft }));
  expect(appState.draft).toEqual(draft);

  // Start two overlapping background refreshes; the second finishes before the first.
  const firstRefresh = hook.refreshComments();
  const secondRefresh = hook.refreshComments();

  await act(async () => {
    releaseSecond({ ok: true, value: { comments: [makeComment("newer")] } });
    await secondRefresh;
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["newer"]);
  expect(appState.draft).toEqual(draft);
  expect(appState.items[0]!.annotations?.some((a) => a.metadata?.kind === "draft")).toBe(true);

  // Stale first refresh resolves afterwards and must be ignored.
  await act(async () => {
    releaseFirst({ ok: true, value: { comments: [makeComment("stale")] } });
    await firstRefresh;
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["newer"]);
  expect(appState.draft).toEqual(draft);
});

test("in-flight saveDraft does not wipe a newer draft opened on another line", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useDiffComments } = await import("../src/diff-viewer/useDiffComments");
  const { initialAppState, reducer } = await import("../src/diff-viewer/state");

  const item = makeItem();
  let appState = reducer(initialAppState({ payload: {} } as never, createDiffViewerStatus("", { loading: false })), {
    type: "append-items",
    items: [item],
  });
  const latestState = { current: appState };
  const dispatch = (action: Parameters<typeof reducer>[1]) => {
    appState = reducer(appState, action);
    latestState.current = appState;
  };

  let releaseSave!: (value: unknown) => void;
  bridgeHandler = (message) => {
    if (message.method === "comments.save") {
      return new Promise((resolve) => {
        releaseSave = resolve;
      });
    }
    return Promise.resolve({ ok: true, value: null });
  };

  let hook!: ReturnType<typeof useDiffComments>;
  function Probe() {
    hook = useDiffComments({
      bridgeAvailable: true,
      canSend: true,
      dispatch: dispatch as never,
      latestState: latestState as never,
      repoRoot: "/repo-a",
    });
    return null;
  }

  root = createRoot(host);
  act(() => root!.render(<Probe />));

  const firstDraft: CommentDraft = { itemId: "item-1", side: "additions", startLine: 1, endLine: 1 };
  const secondDraft: CommentDraft = { itemId: "item-1", side: "additions", startLine: 2, endLine: 2 };
  act(() => dispatch({ type: "set-draft", draft: firstDraft }));
  act(() => hook.saveDraft(item, "first comment"));

  // User opens another inline draft before the first save resolves.
  act(() => dispatch({ type: "set-draft", draft: secondDraft }));
  expect(appState.draft).toBe(secondDraft);

  await act(async () => {
    releaseSave({ ok: true, value: { comment: makeComment("saved-1", { message: "first comment" }) } });
    await Promise.resolve();
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["saved-1"]);
  expect(appState.draft).toBe(secondDraft);

  // Saving the active draft with no newer replacement clears it as expected.
  act(() => hook.saveDraft(item, "second comment"));
  await act(async () => {
    releaseSave({
      ok: true,
      value: { comment: makeComment("saved-2", { startLine: 2, endLine: 2, message: "second comment" }) },
    });
    await Promise.resolve();
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["saved-1", "saved-2"]);
  expect(appState.draft).toBeNull();
});

test("a delayed refreshComments started before a save cannot overwrite the newly saved comment", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useDiffComments } = await import("../src/diff-viewer/useDiffComments");
  const { initialAppState, reducer } = await import("../src/diff-viewer/state");

  const item = makeItem();
  let appState = reducer(initialAppState({ payload: {} } as never, createDiffViewerStatus("", { loading: false })), {
    type: "append-items",
    items: [item],
  });
  const latestState = { current: appState };
  const dispatch = (action: Parameters<typeof reducer>[1]) => {
    appState = reducer(appState, action);
    latestState.current = appState;
  };

  let releaseList!: (value: unknown) => void;
  bridgeHandler = (message) => {
    if (message.method === "comments.list") {
      return new Promise((resolve) => {
        releaseList = resolve;
      });
    }
    if (message.method === "comments.save") {
      return Promise.resolve({ ok: true, value: { comment: makeComment("saved-fresh", { message: "new note" }) } });
    }
    return Promise.resolve({ ok: true, value: null });
  };

  let hook!: ReturnType<typeof useDiffComments>;
  function Probe() {
    hook = useDiffComments({
      bridgeAvailable: true,
      canSend: true,
      commentsThreads: true,
      dispatch: dispatch as never,
      latestState: latestState as never,
      repoRoot: "/repo-a",
    });
    return null;
  }

  root = createRoot(host);
  act(() => root!.render(<Probe />));

  // Background refresh starts before the user saves a new comment.
  const staleRefresh = hook.refreshComments();
  const draft: CommentDraft = { itemId: "item-1", side: "additions", startLine: 1, endLine: 1 };
  act(() => dispatch({ type: "set-draft", draft }));
  await act(async () => {
    hook.saveDraft(item, "new note");
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["saved-fresh"]);

  // The earlier list returns after the save and must not erase the newly saved comment.
  await act(async () => {
    releaseList({ ok: true, value: { comments: [] } });
    await staleRefresh;
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["saved-fresh"]);
});

test("switching repoRoot immediately clears the previous worktree's PR review target", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useDiffComments } = await import("../src/diff-viewer/useDiffComments");
  const { initialAppState, reducer } = await import("../src/diff-viewer/state");

  let appState = initialAppState({ payload: {} } as never, createDiffViewerStatus("", { loading: false }));
  const latestState = { current: appState };
  const dispatch = (action: Parameters<typeof reducer>[1]) => {
    appState = reducer(appState, action);
    latestState.current = appState;
  };

  let hook!: ReturnType<typeof useDiffComments>;
  function Probe({ repoRoot }: { repoRoot: string | null }) {
    hook = useDiffComments({
      bridgeAvailable: true,
      canSend: true,
      dispatch: dispatch as never,
      latestState: latestState as never,
      repoRoot,
    });
    return null;
  }

  root = createRoot(host);
  act(() => root!.render(<Probe repoRoot="/repo-pr" />));

  const review: DiffReviewTarget = {
    url: "https://github.com/owner/repo/pull/42",
    repo: "owner/repo",
    number: 42,
    head: "abc123",
  };
  act(() => hook.onLoaded([makeComment("c1")], review));
  expect(hook.canPost).toBe(true);
  expect(hook.review).toEqual(review);

  act(() => root!.render(<Probe repoRoot="/repo-ordinary" />));
  expect(hook.canPost).toBe(false);
  expect(hook.review).toBeUndefined();
});

test("a mutation overlapping the post-send threaded refresh queues a replacement refresh so sentIn still loads", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useDiffComments } = await import("../src/diff-viewer/useDiffComments");
  const { initialAppState, reducer } = await import("../src/diff-viewer/state");

  const item = makeItem();
  const initial = makeComment("c1", { message: "first" });
  let appState = reducer(initialAppState({ payload: {} } as never, createDiffViewerStatus("", { loading: false })), {
    type: "append-items",
    items: [item],
  });
  appState = reducer(appState, { type: "replace-comments", comments: [initial] });
  const latestState = { current: appState };
  const dispatch = (action: Parameters<typeof reducer>[1]) => {
    appState = reducer(appState, action);
    latestState.current = appState;
  };

  let listCalls = 0;
  let releaseFirstList!: (value: unknown) => void;
  let releaseSecondList!: (value: unknown) => void;
  bridgeHandler = (message) => {
    if (message.method === "comments.sendThreaded") {
      return Promise.resolve({ ok: true, value: null });
    }
    if (message.method === "comments.save") {
      return Promise.resolve({ ok: true, value: { comment: makeComment("c2", { message: "second" }) } });
    }
    if (message.method === "comments.list") {
      listCalls += 1;
      if (listCalls === 1) {
        return new Promise((resolve) => {
          releaseFirstList = resolve;
        });
      }
      return new Promise((resolve) => {
        releaseSecondList = resolve;
      });
    }
    return Promise.resolve({ ok: true, value: null });
  };

  let hook!: ReturnType<typeof useDiffComments>;
  function Probe() {
    hook = useDiffComments({
      bridgeAvailable: true,
      canSend: true,
      commentsThreads: true,
      dispatch: dispatch as never,
      latestState: latestState as never,
      repoRoot: "/repo-a",
    });
    return null;
  }

  root = createRoot(host);
  act(() => root!.render(<Probe />));

  // Send succeeds and starts the required post-send refresh to load `sentIn`.
  await act(async () => {
    hook.send();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(listCalls).toBe(1);

  // User saves a second comment before the post-send refresh returns.
  const draft: CommentDraft = { itemId: "item-1", side: "additions", startLine: 2, endLine: 2 };
  act(() => dispatch({ type: "set-draft", draft }));
  await act(async () => {
    hook.saveDraft(item, "second");
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(appState.comments.map((c) => c.id)).toEqual(["c1", "c2"]);

  // The first refresh resolves (superseded by the save) and must queue a replacement refresh.
  await act(async () => {
    releaseFirstList({ ok: true, value: { comments: [makeComment("c1", { message: "first", sentIn: "chat-1" })] } });
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(listCalls).toBe(2);
  expect(appState.comments.map((c) => c.id)).toEqual(["c1", "c2"]);

  // The replacement refresh delivers both the sent thread (`sentIn`) and the newly saved comment.
  await act(async () => {
    releaseSecondList({
      ok: true,
      value: {
        comments: [makeComment("c1", { message: "first", sentIn: "chat-1" }), makeComment("c2", { message: "second" })],
      },
    });
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(appState.comments.find((c) => c.id === "c1")?.sentIn).toBe("chat-1");
  expect(appState.comments.map((c) => c.id)).toEqual(["c1", "c2"]);
});
