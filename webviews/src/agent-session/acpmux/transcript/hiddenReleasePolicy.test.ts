// l10n-allow-file: unit test fixtures.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  completeHideSnapshot,
  createWarmTabRetentionTimer,
  holdRowsForSnapshot,
  invalidateHideSnapshot,
  markDocumentVisibleForSnapshots,
  registerHideSnapshotOwner,
  resolveHiddenReleasePolicy,
  setHiddenReleasePolicy,
  TRANSCRIPT_ROWS_RESTORED_EVENT,
  WARM_TAB_RETENTION_MS,
  whenHideSnapshotReady,
} from "./hiddenReleasePolicy";

function makeDoc(): Document {
  return new JSDOM("<!doctype html><body></body>").window.document;
}

describe("hiddenReleasePolicy", () => {
  test("event-driven snapshot gate holds release until hide-snapshot owner signals completion", () => {
    const doc = makeDoc();
    const unregister = registerHideSnapshotOwner(doc);
    let readyCount = 0;
    const cancel = whenHideSnapshotReady(doc, () => {
      readyCount += 1;
    });
    expect(readyCount).toBe(0);

    completeHideSnapshot(doc);
    expect(readyCount).toBe(1);

    // Once visible again, the next hide waits for a fresh snapshot completion signal.
    markDocumentVisibleForSnapshots(doc);
    whenHideSnapshotReady(doc, () => {
      readyCount += 1;
    });
    expect(readyCount).toBe(1);
    completeHideSnapshot(doc);
    expect(readyCount).toBe(2);

    cancel();
    unregister();
  });

  test("invalidateHideSnapshot re-arms the barrier after a DOM mutation while parked", () => {
    const doc = makeDoc();
    const unregister = registerHideSnapshotOwner(doc);
    completeHideSnapshot(doc);
    invalidateHideSnapshot(doc);

    let fired = false;
    whenHideSnapshotReady(doc, () => {
      fired = true;
    });
    expect(fired).toBe(false);
    completeHideSnapshot(doc);
    expect(fired).toBe(true);
    unregister();
  });

  test("holdRowsForSnapshot keeps release blocked while async snapshot capture is in flight", () => {
    const doc = makeDoc();
    const releaseHold = holdRowsForSnapshot(doc);
    let fired = false;
    whenHideSnapshotReady(doc, () => {
      fired = true;
    });
    expect(fired).toBe(false);

    releaseHold();
    expect(fired).toBe(true);
  });

  test("cancelling a snapshot-gate waiter drops the callback before completion fires", () => {
    const doc = makeDoc();
    const unregister = registerHideSnapshotOwner(doc);
    let fired = false;
    const cancel = whenHideSnapshotReady(doc, () => {
      fired = true;
    });
    cancel();
    completeHideSnapshot(doc);
    expect(fired).toBe(false);
    unregister();
  });

  test("unregistering the last snapshot owner flushes waiting callbacks", () => {
    const doc = makeDoc();
    const unregister = registerHideSnapshotOwner(doc);
    let fired = false;
    whenHideSnapshotReady(doc, () => {
      fired = true;
    });
    expect(fired).toBe(false);
    unregister();
    expect(fired).toBe(true);
  });

  test("default policy exposes the warm-tab idle retention window and supports scoped overrides", () => {
    const doc = makeDoc();
    expect(resolveHiddenReleasePolicy(doc).retentionMs).toBe(WARM_TAB_RETENTION_MS);
    expect(WARM_TAB_RETENTION_MS).toBe(20_000);
    expect(TRANSCRIPT_ROWS_RESTORED_EVENT).toBe("cmux-transcript-rows-restored");

    const timer = createWarmTabRetentionTimer(doc.defaultView);
    const restore = setHiddenReleasePolicy(doc, { retentionMs: 0, timer });
    expect(resolveHiddenReleasePolicy(doc).retentionMs).toBe(0);
    restore();
    expect(resolveHiddenReleasePolicy(doc).retentionMs).toBe(WARM_TAB_RETENTION_MS);
  });
});
