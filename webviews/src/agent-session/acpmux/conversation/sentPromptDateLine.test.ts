// l10n-allow-file: test fixture text, not shipped UI.
// A prompt sent over an hour after the last answer draws its date line in the send's frame, while it
// still sorts into the ended turn before it (`sentAfterTurn`): the same row, by id, the turn it opens
// draws once acpmux accepts it, so nothing comes in a frame later and moves the prompt down.
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { turnView } from "../../../chat/transcript/conversation/turns";

const HOUR = 36e5;
const START = Date.UTC(2026, 9, 19, 9, 0, 0);
const row = (id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at,
  ...extra,
});

const ended = (): AcpmuxRow[] => [
  row("prompt", "user", START, { text: "Look at the helper" }),
  row("reply", "assistant", START + 1_000, { text: "Done." }),
  row("summary", "turnSummary", START + 2_000, { status: "completed", durationMs: 2_000 }),
];

const ids = (rows: AcpmuxRow[], now: number, working: boolean) =>
  turnView(rows, new Set(), { working, now }).map((entry) => entry.id);

test("a prompt sent over an hour after the answer draws its date line from the send", () => {
  const sentAt = START + 2 * HOUR;
  const sent = [...ended(), row("next", "user", sentAt, { text: "Now fix it", pending: true })];
  const drawn = ids(sent, sentAt, true);
  expect(drawn).toContain("date-next");
  expect(drawn.indexOf("date-next")).toBe(drawn.indexOf("next") - 1);
  const accepted = ids([...ended(), { ...sent.at(-1)!, pending: undefined }], sentAt, true);
  expect(accepted).toContain("date-next");
});

test("a prompt sent within the hour draws no date line, before or after it is accepted", () => {
  const sentAt = START + 10 * 60_000;
  const sent = [...ended(), row("next", "user", sentAt, { text: "Now fix it", pending: true })];
  expect(ids(sent, sentAt, true)).not.toContain("date-next");
  expect(ids([...ended(), { ...sent.at(-1)!, pending: undefined }], sentAt, true)).not.toContain("date-next");
});
