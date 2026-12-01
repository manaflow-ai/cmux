// l10n-allow-file: test prompts and replies, not shipped UI.
// A message the person sends into a running turn (cmux#66217). The turn drew "Working for 3m 25s ›"
// over the work before the message, its rule, the message and "Thinking": a header frozen at the
// answer before the message, or, once the agent's final answer had come, "Worked for 0s" under the
// message while the agent went on, and the pane's own row of a message still on its way not drawn.
// Now it draws as it will end (turnFoldSteered `in-order`): "Worked for" over the stretch before the
// message, the message, then "Working for" under it, timed from it, the same row its "Worked for"
// becomes when the turn ends. A prompt queued behind the turn is no steer: the turn stays one live
// group under its prompt's "Working for", with nothing ended in it.
import { expect, test } from "bun:test";
import { isEditCard, type AcpmuxRow } from "../../../chat/transcript/model";
import { turnView } from "../../../chat/transcript/conversation/turns";

const T = 1_800_000_000_000;
const STEER_AT = T + 206_000;

const call = (id: string, at: number, status = "completed"): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind: "activity",
  toolCount: 1,
  items: [
    {
      kind: "tool",
      text: "Bash",
      tool: {
        id: `call-${id}`,
        title: id,
        kind: "execute",
        status,
        command: `echo ${id}`,
      },
    },
  ],
});
const reply = (id: string, at: number, text: string, final: boolean): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind: "assistant",
  text,
  ...(final && { assistantPhase: "final_answer" as const }),
});

/// How the person's message reaches the turn: acpmux's record once the agent read it, its record
/// while it waits for the agent's next step, and the pane's own row while it is still on its way.
const messages: Record<string, Partial<AcpmuxRow>> = {
  steered: { steer: "landed" },
  "steered, not read yet": { steer: "waiting" },
  "steered, still on its way": {
    pending: true,
    delivery: { queued: true, promptId: "s1" },
  } as Partial<AcpmuxRow>,
};

function turn(message: Partial<AcpmuxRow>, final: boolean, after: AcpmuxRow[]): AcpmuxRow[] {
  return [
    { id: "p1", version: 1, at: T, kind: "user", text: "Fix the grid" },
    call("ls", T + 10_000),
    reply("a1", T + 205_000, "Fixed, opening the PR.", final),
    {
      id: "s1",
      version: 1,
      at: STEER_AT,
      kind: "user",
      text: "give me the pr asap",
      ...message,
    },
    ...after,
  ];
}

const live = (rows: AcpmuxRow[]): AcpmuxRow[] =>
  turnView(rows, new Set(), {
    now: T + 230_000,
    working: true,
    turnStartedAtMs: T,
  });
const headers = (rows: AcpmuxRow[]) => rows.filter((row) => row.kind === "worked");

for (const [name, message] of Object.entries(messages))
  for (const final of [false, true]) {
    const said = final ? "after the final answer" : "after a reply";
    test(`${name}, ${said}, while the agent works on: Worked for over the stretch, Working for under the message`, () => {
      const rows = live(turn(message, final, [call("gh", T + 207_000, "in_progress")]));
      const ids = rows.map((row) => row.id);
      const [before, under] = headers(rows);
      // The stretch before the message is finished: "Worked for 3m 26s", never a running header.
      expect(before).toMatchObject({ id: "worked-p1", durationMs: 206_000 });
      expect(before!.turnPhase).toBeUndefined();
      // The message draws, and the turn's live header stands under it, ticking from it.
      expect(ids.indexOf("s1")).toBeGreaterThan(ids.indexOf("worked-p1"));
      expect(under).toMatchObject({ id: "worked-s1", turnPhase: "running", at: STEER_AT });
      expect(under!.durationMs).toBeUndefined();
      expect(ids.indexOf("worked-s1")).toBe(ids.indexOf("s1") + 1);
      // One running header in the turn, and never one held at a time ("frozen Working for").
      expect(rows.filter((row) => row.turnPhase === "running")).toHaveLength(1);
      expect(rows.at(-1)!.kind).toBe("thinking");
    });

    test(`${name}, ${said}, nothing since: the line under the message times the wait from it`, () => {
      const rows = live(turn(message, final, []));
      // No header under the message yet: the ended turn draws one only over work, so a reply alone
      // after it would take it away again.
      expect(headers(rows).map((row) => [row.id, row.turnPhase])).toEqual([["worked-p1", undefined]]);
      const line = rows.at(-1)!;
      expect(rows.at(-2)!.id).toBe("s1");
      expect(line.kind).toBe("thinking");
      expect(line.untimed).toBeFalsy();
      expect(line.headed).toBeFalsy();
    });
  }

const end = (rows: AcpmuxRow[]) =>
  turnView(
    [
      ...rows,
      {
        id: "sum",
        version: 1,
        at: T + 221_000,
        kind: "turnSummary",
        status: "completed",
        durationMs: 221_000,
        turnStartedAtMs: T,
      },
    ],
    new Set(),
    { now: T + 230_000, working: false },
  );
/// The rows a frame draws, but the live line and the turn's own footer: what the end must not move.
const kept = (rows: AcpmuxRow[]) =>
  rows.filter((row) => row.kind !== "thinking" && (row.kind !== "turnSummary" || row.superseded)).map((row) => row.id);

for (const final of [false, true])
  test(`steered ${final ? "after the final answer" : "after a reply"}, answered with a reply alone: nothing moves`, () => {
    const answered = turn(messages.steered!, final, [reply("a2", T + 220_000, "Here it is.", final)]);
    const going = turn(messages.steered!, final, []);
    expect(kept(live(answered)).slice(0, kept(live(going)).length)).toEqual(kept(live(going)));
    expect(kept(end(answered))).toEqual(kept(live(answered)));
  });

test("a call still running when the person sent stays in the fold it started in, through the end", () => {
  const running = { ...call("build", T + 150_000, "in_progress") };
  const done = call("build", T + 150_000);
  const at = (rows: AcpmuxRow[]) => [
    { id: "p1", version: 1, at: T, kind: "user", text: "Fix the grid" } as AcpmuxRow,
    call("ls", T + 10_000),
    reply("a1", T + 140_000, "Building it now.", false),
    ...rows,
  ];
  const steer = {
    id: "s1",
    version: 1,
    at: STEER_AT,
    kind: "user",
    text: "also the docs",
    steer: "landed",
  } as AcpmuxRow;
  const going = live(at([running, steer, call("docs", T + 207_000, "in_progress")]));
  const ended = end(at([done, steer, call("docs", T + 207_000), reply("a2", T + 220_000, "Both done.", false)]));
  // The call draws in neither frame outside its fold, and the fold under the message holds the same.
  expect(kept(going).some((id) => id.startsWith("build"))).toBe(false);
  expect(kept(ended).some((id) => id.startsWith("build"))).toBe(false);
  expect(headers(going).map((row) => row.id)).toEqual(["worked-p1", "worked-s1"]);
  expect(headers(ended).map((row) => row.id)).toEqual(["worked-p1", "worked-s1"]);
  // The stretch's time reads the same while the call runs on past the send, after it ended, and at
  // the turn's end: prompt to message (the dev build read 24s, 35s, 24s).
  const endedLater = {
    ...done,
    items: [{ ...done.items![0]!, tool: { ...done.items![0]!.tool!, startedAt: T + 150_000, endedAt: T + 230_000 } }],
  };
  const ranOn = live(at([endedLater, steer, call("docs", T + 207_000, "in_progress")]));
  for (const rows of [going, ranOn, ended]) expect(headers(rows)[0]!.durationMs).toBe(STEER_AT - T);
});

test("the stretch's Worked for reads the ended turn's time when the harness started after the prompt", () => {
  const rows = turn(messages.steered!, false, [call("gh", T + 207_000)]);
  const going = turnView(rows, new Set(), { now: T + 230_000, working: true, turnStartedAtMs: T + 5_000 });
  const ended = end([...rows, reply("a2", T + 220_000, "Here.", false)]);
  expect(headers(going)[0]!.durationMs).toBe(headers(ended)[0]!.durationMs);
});

for (const final of [false, true])
  test(`steered ${final ? "after the final answer" : "after a reply"}: the end changes the live header's words, nothing else`, () => {
    const going = turn(messages.steered!, final, [call("gh", T + 207_000)]);
    const answered = [...going, reply("a2", T + 220_000, "https://github.com/x/y/pull/1", final)];
    const ended = turnView(
      [
        ...answered,
        {
          id: "sum",
          version: 1,
          at: T + 221_000,
          kind: "turnSummary",
          status: "completed",
          durationMs: 221_000,
          turnStartedAtMs: T,
        },
      ],
      new Set(),
      { now: T + 230_000, working: false },
    );
    const before = live(answered).filter((row) => row.kind !== "thinking");
    const after = ended.filter((row) => row.kind !== "turnSummary" || row.superseded);
    expect(after.map((row) => row.id)).toEqual(before.map((row) => row.id));
    const [, under] = headers(ended);
    // The stretch after the message ends at its own answer (else the turn's end), never at the one
    // before the message ("Worked for 0s").
    expect(under).toMatchObject({
      id: "worked-s1",
      durationMs: final ? 14_000 : 15_000,
    });
    expect(under!.turnPhase).toBeUndefined();
  });

test("a prompt queued behind the running turn ends nothing in it: one live Working for, no stretch footer", () => {
  const rows = live([
    { id: "p1", version: 1, at: T, kind: "user", text: "Fix the grid" },
    call("ls", T + 10_000),
    reply("a1", T + 205_000, "Fixed, opening the PR.", false),
    {
      id: "q1",
      version: 1,
      at: STEER_AT,
      kind: "user",
      text: "then update the docs",
      pending: true,
    },
    call("gh", T + 207_000, "in_progress"),
  ]);
  expect(headers(rows).map((row) => [row.id, row.turnPhase, row.durationMs])).toEqual([
    ["worked-p1", "running", undefined],
  ]);
  expect(rows.some((row) => row.kind === "turnSummary")).toBe(false);
  expect(rows.at(-1)!.kind).toBe("thinking");
});

const wrapUp = (at: number): AcpmuxRow =>
  ({
    id: "w1",
    version: 1,
    at,
    kind: "activity",
    items: [
      {
        id: "w1-call",
        tool: {
          id: "w1-call",
          title: "mcp__acpmux__wrap_up",
          kind: "other",
          status: "completed",
          inputSummary: JSON.stringify({ recap: "Opened the PR.", ask: "Merge it?", actions: ["Merge", "Not now"] }),
        },
      },
    ],
  }) as unknown as AcpmuxRow;

for (const [name, first, second] of [
  ["a reply after the message", false, undefined],
  ["the final answer before it, commentary after", true, "commentary"],
] as const)
  test(`a wrap-up after ${name}: the card keeps its id and place through the end`, () => {
    const rows = [
      ...turn(messages.steered!, first, [call("x", T + 207_000)]),
      { ...reply("a2", T + 210_000, "PR is up.", false), ...(second && { assistantPhase: second }) },
      wrapUp(T + 211_000),
    ];
    const order = (shown: AcpmuxRow[]) =>
      shown
        .filter((row) => ["a1", "s1", ...(second ? [] : ["a2"])].includes(row.id) || row.kind === "nextStep")
        .map((row) => row.id);
    // Commentary after the message folds at the end, as any turn's does; the card stays where it was.
    expect(order(end(rows))).toEqual(order(live(rows)));
    expect(order(live(rows)).filter((id) => id.startsWith("nextStep"))).toHaveLength(1);
  });

const edit = (id: string, at: number, path: string): AcpmuxRow => ({
  id,
  version: 1,
  at,
  kind: "activity",
  toolCount: 1,
  items: [
    {
      kind: "tool",
      text: "Edit",
      tool: {
        id: `call-${id}`,
        title: `Edit ${path}`,
        kind: "edit",
        status: "completed",
        startedAt: at,
        endedAt: at + 500,
        diffs: [{ path, oldText: "a\n", newText: "b\n" }],
      },
    },
  ],
});

for (const final of [false, true])
  test(`steered after edits (${final ? "after final answer" : "mid-turn"}): no edited-files card above the steer while running; one at the end`, () => {
    const running = [
      { id: "p1", version: 1, at: T, kind: "user", text: "Align the divider" } as AcpmuxRow,
      edit("e1", T + 10_000, "a.ts"),
      edit("e2", T + 20_000, "b.ts"),
      reply("a1", T + 30_000, "Updated both files.", final),
      {
        id: "s1",
        version: 1,
        at: STEER_AT,
        kind: "user",
        text: "align with the left tip of +",
        steer: "landed",
      } as AcpmuxRow,
      call("check", T + 207_000, "in_progress"),
    ];
    const going = live(running);
    expect(going.some(isEditCard)).toBe(false);
    expect(going.some((row) => row.ended)).toBe(false);
    // Opening the fold above the steer still shows the folded edit calls inside it.
    const opened = turnView(running, new Set(["worked-p1"]), {
      now: T + 230_000,
      working: true,
      turnStartedAtMs: T,
    });
    expect(opened.some(isEditCard)).toBe(false);
    expect(opened.some((row) => row.id.startsWith("e1"))).toBe(true);
    // Once the turn ends, one merged edited-files card draws at the end, after the final reply.
    const finished = end([
      ...running.slice(0, -1),
      edit("e3", T + 210_000, "c.ts"),
      reply("a2", T + 220_000, "Aligned.", true),
    ]);
    const cards = finished.filter(isEditCard);
    expect(cards).toHaveLength(1);
    expect(cards[0]!.merged).toEqual(["e1", "e2", "e3"]);
    expect(finished.indexOf(cards[0]!)).toBeGreaterThan(finished.findIndex((row) => row.id === "a2"));
  });

test("steered twice after edits: no edited-files card lands under the first steer while the turn runs", () => {
  const running: AcpmuxRow[] = [
    { id: "p1", version: 1, at: T, kind: "user", text: "Align the divider" },
    edit("e1", T + 10_000, "a.ts"),
    edit("e2", T + 20_000, "b.ts"),
    { id: "s1", version: 1, at: STEER_AT, kind: "user", text: "left tip of +", steer: "landed" },
    { id: "s2", version: 1, at: STEER_AT + 1_000, kind: "user", text: "think about it", steer: "landed" },
    call("check", STEER_AT + 2_000, "in_progress"),
  ];
  const going = live(running);
  expect(going.some(isEditCard)).toBe(false);
  expect(going.map((row) => row.id).indexOf("s2")).toBe(going.map((row) => row.id).indexOf("s1") + 1);
  const finished = end([
    ...running.slice(0, -1),
    call("check", STEER_AT + 2_000),
    reply("a2", T + 220_000, "Done.", true),
  ]);
  const cards = finished.filter(isEditCard);
  expect(cards).toHaveLength(1);
  expect(finished.indexOf(cards[0]!)).toBeGreaterThan(finished.findIndex((row) => row.id === "a2"));
});
