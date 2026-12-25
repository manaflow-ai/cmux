// Hover-revealed action bars under user prompt bubbles and assistant replies must bridge their
// vertical gap continuously and stay stacked above zero-height sibling rows so moving from the
// message onto Copy never drops hover or gets occluded by an adjacent row's .acpmux-row__gap.
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";

const css = fs.readFileSync(
  path.resolve(import.meta.dir, "../src/agent-session/acpmux/conversation/conversation.css"),
  "utf8",
);
const rowFrame = fs.readFileSync(
  path.resolve(import.meta.dir, "../src/agent-session/acpmux/transcript/RowFrame.tsx"),
  "utf8",
);

function ruleBody(selectorFragment: string): string {
  const escaped = selectorFragment.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const match = new RegExp(`${escaped}\\s*\\{([^}]*)\\}`).exec(css);
  expect(match, `expected CSS rule for ${selectorFragment}`).not.toBeNull();
  return match![1]!;
}

test(".cv-user establishes a positioned stacking context above .acpmux-row__gap", () => {
  const userRule = ruleBody(".cv-user");
  expect(userRule).toContain("position: relative");
  expect(userRule).toContain("z-index: var(--layer-raised)");
});

test("user prompt bubble and action-row hover bridges overlap cleanly without subpixel seams", () => {
  const bubbleAfter = ruleBody(".cv-user__bubble::after");
  expect(bubbleAfter).toContain("top: calc(100% - var(--grid-half-step))");
  expect(bubbleAfter).toContain("inset-inline: 0 calc(-1 * var(--cv-action-inset))");

  const actionsRule = ruleBody(".cv-user > .cv-user__body > .cv-user__bubble ~ .cv-user__actions");
  expect(actionsRule).toContain("position: absolute");
  expect(actionsRule).toContain("z-index: var(--layer-raised)");

  const actionsBefore = ruleBody(".cv-user > .cv-user__body > .cv-user__bubble ~ .cv-user__actions::before");
  expect(actionsBefore).toContain("bottom: 100%");
  expect(actionsBefore).toContain("inset-inline: calc(-1 * var(--grid-base))");
  expect(actionsBefore).toContain("+ var(--grid-base)");
});

test("user and assistant rows stack above zero-height divider/empty sibling rows at rest and on hover", () => {
  const resting = ruleBody("article.acpmux-row.acpmux-user,\narticle.acpmux-row.acpmux-assistant");
  expect(resting).toContain("z-index: var(--layer-raised)");

  const active = ruleBody("article.acpmux-row.acpmux-assistant[data-popup-within]");
  expect(active).toContain("z-index: calc(var(--layer-raised) + 1)");

  const zeroHeight = ruleBody("article.acpmux-row:not(:has(> :not(.acpmux-row__gap))):hover");
  expect(zeroHeight).toContain("z-index: 0");

  // Empty/hidden user or assistant rows (e.g. carried steer openers) must stay at z-index 0 even
  // at rest, never inheriting article.acpmux-row.acpmux-user's --layer-raised and occluding Copy
  // when approached from below or beside without crossing the bubble first.
  expect(css).toContain("article.acpmux-row[data-empty-row],");
  expect(css).toContain("article.acpmux-row:not(:has(> :not(.acpmux-row__gap))),");
  expect(css).toContain("article.acpmux-row:not(:has(> :not(.acpmux-row__gap))):focus-visible,");
  expect(css).toContain("article.acpmux-row:not(:has(> :not(.acpmux-row__gap))):has(:focus-visible),");
  expect(rowFrame).toContain('data-empty-row={isEmptyRow(row) ? "true" : undefined}');
});

test("hover grace uses :focus-visible (not stale click :focus-within) and ignores empty sibling rows", () => {
  const graceBlockStart = css.indexOf("--cv-reveal-delay: var(--cmux-hover-grace");
  expect(graceBlockStart).toBeGreaterThan(-1);
  const graceSection = css.slice(graceBlockStart, graceBlockStart + 1600);
  expect(graceSection).not.toContain(":focus-within");
  expect(graceSection).toContain(":is(:hover, :focus-visible, [data-popup-within], [data-turn-revealed])");
  expect(graceSection).toContain(":has(:focus-visible)");
  expect(graceSection).toContain(
    ".acpmux-spacer:has(.acpmux-row:not(.acpmux-date, .acpmux-sinceDivider, [data-empty-row]):hover)",
  );
});

test("assistant reply and turn-footer action rows bridge their vertical gap and sit above .acpmux-row__gap", () => {
  const replyActions = ruleBody(".cv-reply-actions");
  expect(replyActions).toContain("z-index: var(--layer-raised)");

  const replyBefore = ruleBody(".cv-reply-actions::before");
  expect(replyBefore).toContain("bottom: 100%");
  expect(replyBefore).toContain("var(--grid-gap-footer)");

  const turnFooterBefore = ruleBody(
    ".cv-turn-actions:not(.cv-turn-actions--empty, .cv-reply-actions) .cv-message-footer-row::before",
  );
  expect(turnFooterBefore).toContain("bottom: 100%");
  expect(turnFooterBefore).toContain("var(--grid-gap-footer)");

  const emptyFooterBefore = ruleBody(".acpmux-turnSummary .cv-turn-actions--empty .cv-message-footer-row::before");
  expect(emptyFooterBefore).toContain("bottom: 100%");
});
