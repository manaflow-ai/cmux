// What a glass floating over the chat covers, for its in-place blur (ui/glass/seeThroughBlur.ts):
// the chat stage's own blocks (its header, the transcript, a strip or a panel in it), never a whole
// column. The Summary popover sits in the stage and Session Info beside the chat's column
// (.acpmux-main), so a column-wide filter would also take the composer and make the column one
// stacking context; the stage's blocks are only what is under the glass. The surfaces themselves are
// skipped by seeThroughBlur.
import type { CoveredCandidates, SeeThroughOptions } from "../../ui/glass/seeThroughBlur";
import { CHAT_DOCK, COMPOSERS } from "../../ui/glass/hoverCardGlass";

export const chatUnderGlass: CoveredCandidates = (surface) =>
  surface.closest(".acpmux-shell")?.querySelectorAll(".acpmux-stage > *") ?? [];

// The composer never takes a filter (it would re-anchor the composer's fixed menus), so a glass over
// it keeps its underlay there: a short pane's Session Info reaches down over the composer. The dock
// is matched with its parts (CHAT_DOCK): matched alone, its empty box on the New chat screen let a
// menu over the New chat composer go clear and its text read through (Lucas, 2026-11-10).
const composer: CoveredCandidates = (surface) => surface.closest(".acpmux-shell")?.querySelectorAll(CHAT_DOCK) ?? [];

/** Session Info's overlay. Over the chat's column it has a foot (data-over-chat, SessionInfo.tsx) that
 * stops it above the composer's stack, so it never covers the composer and never keeps its underlay
 * for it. Measured anyway, the blur's frame read saw the stack grown (the running tray coming in)
 * before the foot followed it later in that frame, and the card flipped its glass to the underlay and
 * back: a flash per tool call while a turn streams (test/session-info-stream-scroll-steady.test.ts).
 * Only the popover, with no foot, reaches over the composer. */
export const chatGlass: SeeThroughOptions = {
  keepUnderlayOver: (surface) => (surface.hasAttribute("data-over-chat") ? [] : composer(surface)),
};

/** The Summary popover: its blocks carry data-glass-under="summary", which summary.css switches off
 * while it hides the card (Find, review, inspect), with no observer to see that happen. */
export const summaryGlass: SeeThroughOptions = { owner: "summary", keepUnderlayOver: composer };

// A hover card (a link's, a pull request's, every ui/Tooltip.tsx card) is the one hover card
// material, ui/glass/hoverCardGlass.ts. Leo, 2026-11-05: "this awkward wannabe glass but kind of
// just opaque thing": Chromium's backdrop left the transcript's text reading through the card's
// tint, so the card blurs what it covers in place, as the Summary popover does.
export { hoverCardUnder as chatUnderHoverCard, hoverCardGlass } from "../../ui/glass/hoverCardGlass";

/** A menu or popover on the App's glass (ui/glass/hostGlass.ts): like a hover card it is portaled out
 * of the shell, covers the stage's blocks, and keeps its underlay over a composer, the chat's or New
 * Tab's (COMPOSERS). */
export const hostGlassCover: SeeThroughOptions = {
  keepUnderlayOver: (surface) => surface.ownerDocument.querySelectorAll(COMPOSERS),
};
