// The relaunch copy's composer kept the new chat strip's 46px slot, the live one did not, and the
// swap moved every row by it (Leo, 2026-11-11, on how the loading looked after restarting).
// `restoredStripSlot` reads the copy for the restored chat only, once, and keeps the answer.
import { afterEach, expect, test } from "bun:test";
import { importWithDom } from "../../../../test/support/importWithDom";

const { resetRestoredDraftsForTests, restoredStripSlot } = await importWithDom(() => import("./restoredDraft"));

const globals = globalThis as unknown as Record<string, unknown>;
const hadWindow = "window" in globalThis;

/// A document whose copy host holds `html` in its shadow root, as boot.ts draws it.
function docWith(html: string | null): Document {
  const shadow =
    html === null
      ? null
      : { querySelector: (sel: string) => (html.includes(sel.split(" > ")[1]!.slice(1)) ? {} : null) };
  return {
    querySelector: (sel: string) => (sel === "cmux-chat-snapshot" && shadow ? { shadowRoot: shadow } : null),
  } as unknown as Document;
}

afterEach(() => {
  resetRestoredDraftsForTests();
  delete globals.__cmuxRestoredChat;
  if (!hadWindow) delete globals.window;
});

function restore(chat: string): void {
  if (!hadWindow) globals.window = globalThis;
  globals.__cmuxRestoredChat = chat;
}

test("the restored chat's copy with the slot gives the slot, and the answer outlives the copy", () => {
  restore("chat-1");
  const copy = docWith('<form class="acpmux-composer"><div class="acpmux-composer-strip-placeholder"></div></form>');
  expect(restoredStripSlot("chat-1", copy)).toBe(true);
  expect(restoredStripSlot("chat-1", docWith(null))).toBe(true);
});

test("a copy without the slot, another chat, or no copy gives none", () => {
  restore("chat-1");
  expect(restoredStripSlot("chat-2", docWith('<div class="acpmux-composer-strip-placeholder">'))).toBe(false);
  expect(restoredStripSlot("chat-1", docWith(null))).toBe(false);
  expect(restoredStripSlot("chat-1", docWith('<form class="acpmux-composer"></form>'))).toBe(false);
  expect(restoredStripSlot(undefined, docWith('<div class="acpmux-composer-strip-placeholder">'))).toBe(false);
});
