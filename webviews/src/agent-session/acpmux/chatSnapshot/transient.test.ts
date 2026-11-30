// The relaunch copy draws only what the next launch's first frame draws. After a restart the copy showed
// the folder-trust question (91 px over the composer) that the live page no longer held, and every row
// jumped down 91 px at the swap (Leo, 2026-11-29: the loading after a restart looked broken). A question
// only the page's memory holds is marked SNAPSHOT_TRANSIENT_ATTRIBUTE and the copy leaves it out.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { captureSnapshot } from "./capture";
import { paintSnapshot } from "./paint";
import { PAGE_STYLE_ID, SNAPSHOT_HOST_TAG, SNAPSHOT_THEME_GLOBAL, SNAPSHOT_TRANSIENT_ATTRIBUTE } from "./shared";
import { ghostOf, placeCopy, TURN_FOLD_ATTR, TURN_FOLD_GHOST } from "../conversation/turnFold";
import { TURN_END_ATTR, TURN_END_CARD } from "../conversation/turnEndFold";
import { askDrawnAtLaunch, type FolderTrustAsk } from "../useFolderTrustAsk";

const CWD = "/Users/someone/project";

function page(stack: string): Document {
  const html = `<!doctype html><html><body><main id="root"><div class="acpmux-scroll"></div><div class="acpmux-dock">${stack}<div class="acpmux-composer">prompt</div></div></main></body></html>`;
  return new JSDOM(html, { pretendToBeVisual: true }).window.document;
}

test("the copy leaves out a stack the next launch won't draw, and keeps the composer", () => {
  const doc = page(
    `<div class="acpmux-permission acpmux-asks-stack" ${SNAPSHOT_TRANSIENT_ATTRIBUTE}=""><div class="cv-fold acpmux-trust-fold" ${SNAPSHOT_TRANSIENT_ATTRIBUTE}=""><div class="acpmux-trust-ask">Trust this folder?</div></div></div>`,
  );
  const snapshot = captureSnapshot(doc, "dark");
  expect(snapshot).toBeDefined();
  expect(snapshot!.html).not.toContain("acpmux-permission");
  expect(snapshot!.html).not.toContain("acpmux-trust-ask");
  expect(snapshot!.html).toContain("acpmux-composer");
  // The live page is not touched: only the copy loses it.
  expect(doc.querySelector(".acpmux-trust-ask")).not.toBeNull();
});

test("a transient question leaves the copy while another card in the stack stays", () => {
  const doc = page(
    `<div class="acpmux-permission acpmux-asks-stack"><div class="cv-fold acpmux-trust-fold" ${SNAPSHOT_TRANSIENT_ATTRIBUTE}=""><div class="acpmux-trust-ask">Trust?</div></div><div class="acpmux-permission-ask">Allow edit?</div></div>`,
  );
  const snapshot = captureSnapshot(doc, "dark");
  expect(snapshot!.html).toContain("acpmux-permission-ask");
  expect(snapshot!.html).not.toContain("acpmux-trust-ask");
});

test("a question the next launch seeds from the kept answer stays in the copy", () => {
  const doc = page(
    `<div class="acpmux-permission acpmux-asks-stack"><div class="cv-fold acpmux-trust-fold"><div class="acpmux-trust-ask">Trust?</div></div></div>`,
  );
  expect(captureSnapshot(doc, "dark")!.html).toContain("acpmux-trust-ask");
});

const pending: FolderTrustAsk = { cwd: CWD, state: "ask" };

test("the next launch draws a pending question its kept answer seeds, as the page draws it now", () => {
  expect(askDrawnAtLaunch(pending, CWD, { cwd: CWD, level: "unknown" }, undefined, true, false)).toBe(true);
  expect(
    askDrawnAtLaunch(
      { cwd: CWD, state: "decided", level: "untrusted" },
      CWD,
      { cwd: CWD, level: "untrusted" },
      undefined,
      true,
      false,
    ),
  ).toBe(true);
  // No question: nothing for the copy to leave out.
  expect(askDrawnAtLaunch(undefined, CWD, undefined, undefined, true, false)).toBe(true);
});

test("a question only this page's memory holds is not drawn at the next launch", () => {
  // No kept answer: the next launch's first frame reads first and draws no question.
  expect(askDrawnAtLaunch(pending, CWD, undefined, undefined, true, false)).toBe(false);
  // A refusal raised it (in memory only, gone after a restart).
  expect(askDrawnAtLaunch(pending, CWD, { cwd: CWD, level: "unknown" }, undefined, true, true)).toBe(false);
  // The kept answer says trusted: the next launch draws no question.
  expect(askDrawnAtLaunch(pending, CWD, { cwd: CWD, level: "trusted" }, undefined, true, false)).toBe(false);
  // A failed save's question is this page's alone.
  expect(
    askDrawnAtLaunch(
      { cwd: CWD, state: "failed", reason: "x" } as FolderTrustAsk,
      CWD,
      { cwd: CWD, level: "unknown" },
      undefined,
      true,
      false,
    ),
  ).toBe(false);
});

test("a copy captured mid-fold drops fold ghosts, morph cards, and folding attributes", () => {
  const dom = new JSDOM(
    `<!doctype html><html><body><main id="root"><div class="acpmux-scroll"><div class="acpmux-thread" ${TURN_END_ATTR}="fade" ${TURN_FOLD_ATTR}="close"><div class="acpmux-row acpmux-assistant" data-row-id="answer">Final answer</div></div></div></main></body></html>`,
    { pretendToBeVisual: true },
  );
  const doc = dom.window.document;
  const thread = doc.querySelector<HTMLElement>(".acpmux-thread")!;
  const answer = thread.querySelector<HTMLElement>('[data-row-id="answer"]')!;
  const progress = doc.createElement("div");
  progress.className = "acpmux-row acpmux-assistant";
  progress.dataset.rowId = "progress-1";
  progress.textContent = "Folded progress message";
  const ghost = ghostOf(progress);
  expect(ghost.hasAttribute(SNAPSHOT_TRANSIENT_ATTRIBUTE)).toBe(true);
  placeCopy(thread, ghost, answer);

  const card = doc.createElement("div");
  card.className = TURN_END_CARD;
  placeCopy(thread, card, thread.firstElementChild);
  expect(card.hasAttribute(SNAPSHOT_TRANSIENT_ATTRIBUTE)).toBe(true);

  // Even a legacy/unmarked ghost without the transient attribute is dropped.
  const unmarked = doc.createElement("div");
  unmarked.className = `acpmux-row ${TURN_FOLD_GHOST}`;
  unmarked.textContent = "Legacy unmarked ghost";
  thread.insertBefore(unmarked, answer);

  const snapshot = captureSnapshot(doc, "dark");
  expect(snapshot).toBeDefined();
  expect(snapshot!.html).toContain("Final answer");
  expect(snapshot!.html).not.toContain("Folded progress message");
  expect(snapshot!.html).not.toContain("Legacy unmarked ghost");
  expect(snapshot!.html).not.toContain(TURN_FOLD_GHOST);
  expect(snapshot!.html).not.toContain(TURN_END_CARD);
  expect(snapshot!.html).not.toContain(TURN_END_ATTR);
  expect(snapshot!.html).not.toContain(TURN_FOLD_ATTR);
  // Live DOM stays untouched until the fold settles.
  expect(thread.querySelectorAll(`.${TURN_FOLD_GHOST}`).length).toBe(2);
  dom.window.close();
});

test("painting an older stored copy strips baked-in fold ghosts and folding attributes", () => {
  const dom = new JSDOM(
    `<!doctype html><html><head><link id="${PAGE_STYLE_ID}" rel="stylesheet" href="https://example.test/pane.css" data-copy="pane-copy.css"></head><body><main id="root"></main></body></html>`,
    { url: "https://example.test/index.html", pretendToBeVisual: true },
  );
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  win[SNAPSHOT_THEME_GLOBAL] = "dark";
  // JSDOM lacks constructable stylesheets: stub CSSStyleSheet so paintSnapshot runs its markup pass.
  class FakeSheet {
    cssRules: CSSRule[] = [];
    replaceSync() {}
  }
  win.CSSStyleSheet = FakeSheet as unknown as typeof CSSStyleSheet;
  const painted = paintSnapshot(win.document, {
    v: 1,
    html:
      `<main id="root"><div class="acpmux-scroll"><div class="acpmux-thread" ${TURN_END_ATTR}="fade" ${TURN_FOLD_ATTR}="close">` +
      `<div class="${TURN_END_CARD}"></div>` +
      `<div class="acpmux-row ${TURN_FOLD_GHOST}">Stale ghost</div>` +
      `<div class="acpmux-row acpmux-assistant" data-row-id="answer">Final answer</div>` +
      `</div></div></main>`,
    width: win.innerWidth,
    height: win.innerHeight,
    root: {},
    body: {},
    sheets: [],
    styles: [],
    theme: "dark",
    savedAt: Date.now(),
  });
  expect(painted).toBe(true);
  const shadow = win.document.querySelector(SNAPSHOT_HOST_TAG)?.shadowRoot;
  expect(shadow).toBeTruthy();
  expect(shadow!.textContent).toContain("Final answer");
  expect(shadow!.textContent).not.toContain("Stale ghost");
  expect(shadow!.querySelector(`.${TURN_FOLD_GHOST}`)).toBeNull();
  expect(shadow!.querySelector(`.${TURN_END_CARD}`)).toBeNull();
  const thread = shadow!.querySelector(".acpmux-thread");
  expect(thread?.hasAttribute(TURN_END_ATTR)).toBe(false);
  expect(thread?.hasAttribute(TURN_FOLD_ATTR)).toBe(false);
  dom.window.close();
});
