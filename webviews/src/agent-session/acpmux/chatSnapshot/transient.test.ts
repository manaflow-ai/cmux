// The relaunch copy draws only what the next launch's first frame draws. After a restart the copy showed
// the folder-trust question (91 px over the composer) that the live page no longer held, and every row
// jumped down 91 px at the swap (Leo, 2026-11-29: the loading after a restart looked broken). A question
// only the page's memory holds is marked SNAPSHOT_TRANSIENT_ATTRIBUTE and the copy leaves it out.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../../../test/support/importWithDom";
const { captureSnapshot } = await importWithDom(() => import("../../../chat/transcript/chatSnapshot/capture"));
const { SNAPSHOT_TRANSIENT_ATTRIBUTE } = await importWithDom(() => import("../../../chat/transcript/chatSnapshot/shared"));
import type { FolderTrustAsk } from "../../../chat/transcript/useFolderTrustAsk";
const { askDrawnAtLaunch } = await importWithDom(() => import("../../../chat/transcript/useFolderTrustAsk"));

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
