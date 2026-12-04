// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Leo, 2026-11-29: "these steered messages probably should just have enough space between to have the
// icons". A person's own messages with nothing drawn between them stand the turn gap apart, which holds
// each one's action row; the `group` look (Leo, 2026-11-27) keeps them the footer gap apart.
import { expect, test } from "bun:test";
import { gridMark, type AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  MARK_MESSAGE,
  MARK_PROMPT,
  TRANSCRIPT_TURN_GAP,
  transcriptGap,
} from "../src/agent-session/acpmux/transcriptGrid";

let clock = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (clock += 1_000),
  ...extra,
});

test("adjacent own messages stand the turn gap apart, room for each one's icons", () => {
  const prompt = row("p", "user", { text: "fix the build" });
  const steer = row("s1", "user", { text: "also the tests", continuesTurn: true } as Partial<AcpmuxRow>);
  const again = row("s2", "user", { text: "and the docs", continuesTurn: true } as Partial<AcpmuxRow>);
  expect(transcriptGap(gridMark(prompt, undefined), gridMark(steer, prompt))).toBe(TRANSCRIPT_TURN_GAP);
  expect(transcriptGap(gridMark(steer, prompt), gridMark(again, steer))).toBe(TRANSCRIPT_TURN_GAP);
  // The action row (28) fits in that gap.
  expect(TRANSCRIPT_TURN_GAP).toBeGreaterThanOrEqual(28);
});

test("a prompt next to a reply keeps the turn gap", () => {
  expect(transcriptGap(MARK_MESSAGE, MARK_PROMPT)).toBe(TRANSCRIPT_TURN_GAP);
  expect(transcriptGap(MARK_PROMPT, MARK_MESSAGE)).toBe(TRANSCRIPT_TURN_GAP);
});
