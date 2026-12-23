import { afterEach, expect, test } from "bun:test";
import { setChipHost } from "../src/agent-session/acpmux/chips/host";
import {
  inlineFaceImage,
  inlinedFacesStats,
  MAX_INLINED_FACE_CHARS,
  MAX_INLINED_FACES,
  resetInlinedFacesForTest,
} from "../src/agent-session/acpmux/multiplayer/facesModel";
import {
  closeComputerUsePreview,
  computerUsePreviewViewStats,
  currentComputerUsePreview,
  dropComputerUsePreviewView,
  MAX_PREVIEW_VIEWS,
  moveComputerUsePreview,
  setComputerUsePreview,
  setComputerUsePreviewLingerTimer,
} from "../src/agent-session/acpmux/computerUse/computerUsePreview";
import {
  composerDraftStats,
  draftHistory,
  cachePersistedDraft,
  hydratedDraft,
  markDraftRead,
  readPersistedDraft,
  MAX_CHAT_DRAFTS,
  forgetQueuedDraft,
  noteDraftEdited,
  noteDraftHeld,
} from "../src/agent-session/acpmux/composerDraft";
import {
  cancelUndo,
  checkUndo,
  MAX_UNDO_STATES,
  resetUndoStoreForTest,
  setUndoCall,
  undoStoreStats,
} from "../src/agent-session/acpmux/turnChanges/undoStore";
import {
  diffAnnotate,
  diffAnnotationStoreStats,
  resetDiffAnnotationsForTest,
  showDiffAnnotations,
  type DiffAnnotation,
} from "../src/diff-viewer/diffAnnotationStore";

const PNG = "data:image/png;base64,iVBORw0KGgo=";

afterEach(() => {
  setChipHost(undefined);
  resetInlinedFacesForTest();
  setComputerUsePreviewLingerTimer(undefined);
  forgetQueuedDraft("held-session");
  resetUndoStoreForTest();
  resetDiffAnnotationsForTest();
});

test("Faces inlined avatar cache enforces count + UTF-16 char budget with LRU and clears rejected in-flight entries", async () => {
  const payload = `data:image/png;base64,${"A".repeat(200_000)}`;
  let hostCalls = 0;
  setChipHost((_method, _params) => {
    hostCalls += 1;
    return Promise.resolve({ src: payload });
  });

  // Prime a hot entry and push 60 x 200 KiB avatars (~12M chars > 8M cap) while keeping hot touched.
  const hot = "https://example.com/hot.png";
  expect(await inlineFaceImage(hot)).toBe(payload);
  for (let i = 0; i < 60; i += 1) {
    await inlineFaceImage(`https://example.com/u${i}.png`);
    if (i % 10 === 0) await inlineFaceImage(hot);
    const stats = inlinedFacesStats();
    expect(stats.entries).toBeLessThanOrEqual(MAX_INLINED_FACES);
    expect(stats.chars).toBeLessThanOrEqual(MAX_INLINED_FACE_CHARS);
  }
  const callsBeforeHot = hostCalls;
  expect(await inlineFaceImage(hot)).toBe(payload);
  expect(hostCalls).toBe(callsBeforeHot);

  // Count cap holds for small entries.
  resetInlinedFacesForTest();
  setChipHost(() => Promise.resolve({ src: PNG }));
  for (let i = 0; i < MAX_INLINED_FACES + 40; i += 1) {
    await inlineFaceImage(`https://example.com/s${i}.png`);
  }
  expect(inlinedFacesStats().entries).toBe(MAX_INLINED_FACES);

  // Oversized avatar bypasses the cache without evicting the working set.
  const beforeOversized = inlinedFacesStats();
  const huge = `data:image/png;base64,${"B".repeat(MAX_INLINED_FACE_CHARS + 64)}`;
  setChipHost(() => Promise.resolve({ src: huge }));
  expect(await inlineFaceImage("https://example.com/huge.png")).toBe(huge);
  expect(inlinedFacesStats()).toEqual(beforeOversized);

  // Failed host fetch resolves to null cleanly without leaking in-flight state.
  setChipHost(() => Promise.reject(new Error("boom")));
  expect(await inlineFaceImage("https://example.com/flaky.png")).toBeNull();
});

test("computerUsePreview evicts inactive closed views past MAX_PREVIEW_VIEWS without evicting live views", () => {
  const liveView = "view-live";
  setComputerUsePreview({ session: "s-live", app: "Safari", frame: PNG }, liveView);
  moveComputerUsePreview("s-live", { width: 320 }, liveView);

  // Create and close MAX_PREVIEW_VIEWS + 40 views.
  for (let i = 0; i < MAX_PREVIEW_VIEWS + 40; i += 1) {
    const view = `view-${i}`;
    setComputerUsePreview({ session: `s-${i}`, app: "Safari", frame: PNG }, view);
    closeComputerUsePreview(`s-${i}`, view);
    setComputerUsePreview(null, view);
  }

  // Completed previews whose linger expires (without host ever sending null) are also evicted.
  const pendingLingers: Array<() => void> = [];
  setComputerUsePreviewLingerTimer((fire) => {
    pendingLingers.push(fire);
    return () => {};
  });
  for (let i = 0; i < MAX_PREVIEW_VIEWS + 12; i += 1) {
    const view = `view-done-${i}`;
    setComputerUsePreview({ session: `sd-${i}`, frame: PNG, done: true }, view);
    while (pendingLingers.length > 0) pendingLingers.shift()!();
  }

  const stats = computerUsePreviewViewStats();
  expect(stats.views).toBeLessThanOrEqual(MAX_PREVIEW_VIEWS);
  expect(stats.closedViews).toBeLessThanOrEqual(MAX_PREVIEW_VIEWS);
  expect(stats.moveViews).toBeLessThanOrEqual(MAX_PREVIEW_VIEWS);
  expect(stats.widthViews).toBeLessThanOrEqual(MAX_PREVIEW_VIEWS);

  // Active view with a live card was never evicted.
  expect(currentComputerUsePreview(liveView)?.place?.width).toBe(320);

  dropComputerUsePreviewView(liveView);
  expect(currentComputerUsePreview(liveView)).toBeNull();
});

test("composerDraft bounds settled chat metadata via LRU while protecting sessions with held drafts", () => {
  noteDraftEdited("held-session");
  noteDraftHeld("held-session", "unsaved text");

  // Simulate a settled chat with a remount copy in localStorage.
  cachePersistedDraft("evicted-settled", "old draft");
  markDraftRead("evicted-settled");

  for (let i = 0; i < MAX_CHAT_DRAFTS + 80; i += 1) {
    markDraftRead(`settled-${i}`);
  }

  const stats = composerDraftStats();
  expect(stats.chatDrafts).toBeLessThanOrEqual(MAX_CHAT_DRAFTS);
  expect(stats.draftSettles).toBeLessThanOrEqual(MAX_CHAT_DRAFTS);

  // Evicting the settled chat discarded its stale localStorage remount copy so returning after
  // another pane updated acpmux's draft adopts the newer draft without resurrecting "old draft".
  expect(readPersistedDraft("evicted-settled")).toBeUndefined();
  const rehydrated = hydratedDraft({
    current: readPersistedDraft("evicted-settled") ?? "",
    restored: "newer draft from another pane",
    ...draftHistory("evicted-settled"),
  });
  expect(rehydrated).toEqual({ text: "newer draft from another pane", shown: true, write: false });

  // Session with an active held draft was never evicted.
  const held = draftHistory("held-session");
  expect(held.edited).toBe(true);
});

test("undoStore deletes cancelled entries and bounds settled states without evicting confirming cards", async () => {
  setUndoCall(() => Promise.resolve({ files: [] }));

  // Confirming card stays protected while > MAX_UNDO_STATES other cards fail/settle.
  await checkUndo("confirming-card", []);
  setUndoCall(() => Promise.reject(new Error("host unavailable")));
  for (let i = 0; i < MAX_UNDO_STATES + 50; i += 1) {
    await checkUndo(`failed-${i}`, []);
  }
  expect(undoStoreStats().entries).toBeLessThanOrEqual(MAX_UNDO_STATES);

  // Cancelling deletes the key instead of pinning an idle entry.
  const beforeCancel = undoStoreStats().entries;
  cancelUndo("confirming-card");
  expect(undoStoreStats().entries).toBe(beforeCancel - 1);
});

function makeAnnotation(root: string, id: string): DiffAnnotation {
  return {
    id,
    text: `note ${id}`,
    where: { kind: "diff", root, path: "a.ts", side: "additions", startLine: 1, endLine: 1 },
    source: { messageId: "m1", startOffset: 0, endOffset: 4 },
  };
}

test("diffAnnotationStore deletes empty roots immediately and preserves unsent user notes", () => {
  showDiffAnnotations("/repo/cleared");
  diffAnnotate({ op: "put", annotation: makeAnnotation("/repo/cleared", "a1") });
  expect(diffAnnotationStoreStats()).toEqual({ roots: 1, annotations: 1 });
  diffAnnotate({ op: "remove", id: "a1" });
  expect(diffAnnotationStoreStats()).toEqual({ roots: 0, annotations: 0 });

  for (let i = 0; i < 80; i += 1) {
    const root = `/repo/unsent-${i}`;
    showDiffAnnotations(root);
    diffAnnotate({ op: "put", annotation: makeAnnotation(root, `n-${i}`) });
  }
  expect(diffAnnotationStoreStats()).toEqual({ roots: 80, annotations: 80 });
});
