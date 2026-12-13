// The new chat strip's kept slot (locationRow.ts `stripSlot`, Composer.tsx). It held 46px under the
// hat for the whole chat: the plan's hat stood that far over the composer card (Lucas, 2026-11-12:
// "its completely detached").
import { expect, test } from "bun:test";
import { stripSlot, type StripSlot } from "./locationRow";

const CHAT = "chat-1";

function sent(stackAbove = false) {
  const shown = stripSlot({}, { visible: true, session: CHAT, queued: false, stackAbove: false }).slot;
  return stripSlot(shown, { visible: false, session: CHAT, queued: false, stackAbove });
}

test("the first send keeps the strip's slot while nothing stands over the composer", () => {
  expect(sent().keep).toBe(true);
});

test("a part over the composer ends the slot, and it does not come back when the part goes", () => {
  const under = sent(true);
  expect(under.keep).toBe(false);
  const after = stripSlot(under.slot, { visible: false, session: CHAT, queued: false, stackAbove: false });
  expect(after.keep).toBe(false);
});

test("another chat never takes the slot; a queue hides it without ending it", () => {
  const held: StripSlot = sent().slot;
  expect(stripSlot(held, { visible: false, session: "chat-2", queued: false, stackAbove: false }).keep).toBe(false);
  const queued = stripSlot(held, { visible: false, session: CHAT, queued: true, stackAbove: false });
  expect(queued.keep).toBe(false);
  expect(stripSlot(queued.slot, { visible: false, session: CHAT, queued: false, stackAbove: false }).keep).toBe(true);
});

// After a relaunch the copy drew the composer with the slot (134px) and the live one came up without
// it (88px): the swap moved every row 46px. The restored chat's live composer takes the copy's slot.
test("a relaunch copy that drew the slot gives the restored chat's live composer the same slot", () => {
  const restored = stripSlot({}, { visible: false, session: CHAT, queued: false, stackAbove: false, restored: true });
  expect(restored.keep).toBe(true);
  expect(restored.slot.session).toBe(CHAT);
  // Kept from then on as if the strip had been seen, until a part over the composer ends it.
  expect(stripSlot(restored.slot, { visible: false, session: CHAT, queued: false, stackAbove: false }).keep).toBe(true);
  expect(stripSlot(restored.slot, { visible: false, session: CHAT, queued: false, stackAbove: true }).keep).toBe(false);
});

test("without the copy's slot, or with a part over the composer, a restored chat takes none", () => {
  expect(stripSlot({}, { visible: false, session: CHAT, queued: false, stackAbove: false }).keep).toBe(false);
  expect(stripSlot({}, { visible: false, session: CHAT, queued: false, stackAbove: true, restored: true }).keep).toBe(
    false,
  );
  expect(stripSlot({}, { visible: false, queued: false, stackAbove: false, restored: true }).keep).toBe(false);
});
