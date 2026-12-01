// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The web transcript's row pipeline at the largest real chat (RFD 0225 gap 5; docs/benches/coverage-map.md row 6):
// 100,000 transcript rows (25,000 finished turns of a prompt, a work group, a reply and a summary), then a live turn
// whose reply streams one chunk per event, as a snapshot does: a new rows array with only the last row new. Each event
// goes through what App.tsx `turnRowsShown` runs (turnViewFrom, then subagentRowsFrom), each building on the last.
//
// Counted, not timed, so the verdict is the same on any runner: per streamed event, how many drawn rows are new
// objects (not the previous event's row at that index). A drawn row that is a new object is a row React draws again
// and every per-row cache misses, so a change that rebuilds the list on each token, or past the live turn, is red
// here at once. Budget: at most NEW_ROWS_PER_EVENT new drawn rows per event, and the turns before the live one
// reused (TurnView `reusedRows`) at every event. The same pipeline timed: `bun bench/transcript-view-rows.bench.ts`.
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { turnViewFrom, type TurnView } from "../src/agent-session/acpmux/conversation/turns";
import { subagentRowsFrom, type SubagentRows } from "../src/agent-session/acpmux/subagents/subagentRows";
import { activity, assistant, summary, thought, tool, user } from "../src/gallery/fixtures/acpmux";

const TURNS = 25_000;
const EVENTS = 200;
const NEW_ROWS_PER_EVENT = 4;

function chatRows(): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  const at = (turn: number) => TURNS + 1 - turn;
  for (let turn = 0; turn < TURNS; turn += 1) {
    const id = `t${turn}`;
    rows.push(user(`Fix flaky test ${turn}`, at(turn), { id: `${id}-user` }));
    rows.push(
      activity(
        [
          thought(`The retry in test ${turn} races a real timer.`, {
            startedAt: 0,
            endedAt: 4_000,
          }),
          tool(`Read src/retry${turn}.ts`, "read", "completed", {
            locations: [{ path: `src/retry${turn}.ts` }],
          }),
          tool(`bun test retry${turn}`, "execute", "completed", {
            command: `bun test retry${turn}`,
            output: "1 pass",
          }),
        ],
        at(turn),
        { id: `${id}-work` },
      ),
    );
    rows.push(
      assistant(`Turn ${turn}: fake timers make it deterministic.`, at(turn), {
        id: `${id}-answer`,
      }),
    );
    rows.push(
      summary(at(turn), {
        id: `${id}-summary`,
        status: "completed",
        toolCount: 2,
        durationMs: 12_000,
      }),
    );
  }
  rows.push(user("One more", 1, { id: "live-user" }));
  return rows;
}

test("a streamed token redraws only the live turn's rows in a 100,000-row chat", () => {
  const open = new Set<string>();
  const base = chatRows();
  expect(base.length).toBeGreaterThan(100_000);
  let turns: TurnView = turnViewFrom(base, open, { working: true });
  let subagents: SubagentRows = subagentRowsFrom(turns.rows, open);
  const drawn = turns.rows.length;
  let reply = "";
  let worstNew = 0;
  let leastReused = Number.POSITIVE_INFINITY;
  for (let event = 0; event < EVENTS; event += 1) {
    reply += "word ";
    const rows = [...base, assistant(reply, 0, { id: "live-answer" })];
    const before = subagents.rows;
    turns = turnViewFrom(rows, open, { working: true }, turns);
    subagents = subagentRowsFrom(turns.rows, open, subagents);
    let fresh = 0;
    for (let index = 0; index < subagents.rows.length; index += 1)
      if (subagents.rows[index] !== before[index]) fresh += 1;
    worstNew = Math.max(worstNew, fresh);
    if (event > 0) leastReused = Math.min(leastReused, turns.reusedRows ?? 0);
  }
  console.log(
    `transcript rows at scale: ${base.length} rows, ${drawn} drawn; per streamed event at most ${worstNew} new drawn rows, ` +
      `at least ${leastReused} reused (budget ${NEW_ROWS_PER_EVENT} new)`,
  );
  expect(worstNew).toBeLessThanOrEqual(NEW_ROWS_PER_EVENT);
  expect(leastReused).toBeGreaterThanOrEqual(drawn - NEW_ROWS_PER_EVENT);
}, 60_000);
