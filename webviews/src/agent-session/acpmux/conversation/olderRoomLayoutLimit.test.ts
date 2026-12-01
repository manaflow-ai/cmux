// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A chat grown live to 1M rows draws its newest turn (cmuxterm-hq goals/chats-flat-at-any-length.md). Leo: "honestly
// how about we either go further on the goal or find more goals and better goals? without trying to reward hack, of
// course" and "ya ok i'd like us to aim for smooth 120hz tbh".
//
// Before: a followed chat's oldest records shed every ~125 turns (direct.ts `shedOlderHeld`), and the transcript gave
// the rows that left the top to the room above them (VirtualTranscript `heightLeftAbove`) with no bound, so its
// content grew with the whole chat. Past 2^25 px, the most Chromium and WebKit lay out, the scroller clamped and the
// newest rows laid out past its end: bench/chat-felt-scroll.bench.ts at 400k and 1M rows stopped ~175 turns short
// of the newest answer (its scroller read 33,553,656 + 776 = 2^25), Jump to latest included.
import { expect, test } from "bun:test";

import type { AcpmuxRow } from "../../../chat/transcript/model";
import {
  LAYOUT_HEIGHT_LIMIT,
  type OlderReserve,
  olderReserve,
  ROOM_AND_ROWS_MAX,
  roomWithLeftAbove,
} from "../../../chat/transcript/conversation/olderReserve";

// A turn: a prompt and a reply, 187 px together, as the bench's grown turns draw at 1200 px wide.
const TURN_PX = 187;
const turn = (n: number): AcpmuxRow[] =>
  [
    { id: `u${n}`, kind: "user", text: `Grown question ${n}` },
    { id: `a${n}`, kind: "assistant", text: `Grown answer ${n}` },
  ] as unknown as AcpmuxRow[];
const held = (from: number, to: number) => Array.from({ length: to - from }, (_, i) => turn(from + i)).flat();

/// The transcript's passes over a chat grown live by `turns` turns, held `window` turns at a time and shedding `shed`
/// turns at once, as VirtualTranscript runs them: the rows that left the top go into the room (`roomWithLeftAbove`),
/// then the pass's room (`olderReserve`). The tallest the room and rows laid out, and the room at the end.
function grown(turns: number, window = 250, shed = 125) {
  let state: OlderReserve | undefined;
  let tallest = 0;
  let room = 0;
  let first = 1;
  for (let last = window; last <= turns; last += shed) {
    first = last - window + 1;
    const rows = held(first, last + 1);
    const rowsHeight = rows.length * (TURN_PX / 2);
    if (state && first > 1) state = roomWithLeftAbove(state, shed * TURN_PX, rowsHeight);
    const pass = olderReserve(state, {
      sessionId: "s",
      rows,
      rowTop: (index) => index * (TURN_PX / 2),
      rowsHeight,
      canLoadOlder: true,
      earlier: first - 1,
    });
    state = pass.state;
    room = pass.reserve;
    tallest = Math.max(tallest, pass.reserve + rowsHeight);
  }
  return { tallest, room };
}

test("a chat grown live to 1M rows lays out under the browser's limit, so its newest rows draw", () => {
  const million = grown(500_000);
  expect(million.tallest).toBeLessThanOrEqual(ROOM_AND_ROWS_MAX);
  expect(million.tallest).toBeLessThan(LAYOUT_HEIGHT_LIMIT);
  // Held at the bound, not shrunk under it: the thumb still says the chat is long.
  expect(million.room).toBeGreaterThan(ROOM_AND_ROWS_MAX - 250 * TURN_PX - 1);
});

test("below the bound the rows that left still give the room their whole height, as before", () => {
  const short = grown(20_000);
  // 19,750 turns left above (the first window's rows came with no room: nothing older).
  expect(short.room).toBe((20_000 - 250) * TURN_PX);
  const state: OlderReserve = { pinId: "u1", pinIndex: 0, rowCount: 2, end: 5000, room: 4000, height: 6000 };
  expect(roomWithLeftAbove(state, 700, 2000)).toEqual({ ...state, room: 4700, end: 5700, unseeded: undefined });
});
