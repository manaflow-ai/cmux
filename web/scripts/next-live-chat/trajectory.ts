// The demo's one turn: a prompt, the agent reading and editing three files, running the tests and
// answering, pushed as the snapshots the daemon sends (AcpmuxSnapshot) at a person's pace. The edits
// are the app's own worked-turn fixture (acpmux/workedTurn.ts), each a real before and after.
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "../agent-session/acpmux/model";
import { sessionEntry } from "../agent-session/acpmux/sessionList";
import { workedTurnRows } from "../agent-session/acpmux/workedTurn";

const TITLE = "Add retries to the fetch helper";
// The site types PROMPT into its New Tab and titles the tab TITLE (live-demo/model.ts CHAT_PROMPT, CHAT_TITLE).
const PROMPT = "Add retries with backoff to the fetch helper";
const REPLY =
  "GETs now retry 408, 429 and gateway errors up to three times, with jittered exponential backoff. " +
  "POSTs retry only when the caller passes a policy.\n\n" +
  "I added three tests for the retry paths, and `bun test src/net` passes.";
const ROOT = "/Users/you/src/web";

const catalog = [{ id: "claude", name: "Claude", models: [{ id: "opus", name: "Opus 5.5" }] }];

function base(): AcpmuxSnapshot {
  return {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [sessionEntry({ sessionId: "demo", title: TITLE, harness: "claude", cwd: ROOT })],
    summary: { sessionId: "demo", title: TITLE, harness: "claude", model: "opus", effort: "medium" },
    connection: "connected",
    sessionId: "demo",
    isWorking: false,
    queue: [],
    catalog,
    canLoadOlder: false,
  } as AcpmuxSnapshot;
}

type Tool = NonNullable<AcpmuxActivity["tool"]>;
/** The fixture's three edits, retargeted at this demo's checkout. */
function edits(): AcpmuxActivity[] {
  const activity = workedTurnRows(0).find((row) => row.kind === "activity");
  return (activity?.items ?? []).map((item) => ({
    ...item,
    tool: item.tool && {
      ...item.tool,
      diffs: item.tool.diffs?.map((diff) => ({ ...diff, path: diff.path.replace("/Users/preview/src/web", ROOT) })),
    },
  }));
}

const read = (): AcpmuxActivity => ({
  kind: "tool",
  text: "Read",
  tool: {
    id: "demo-read",
    title: "Read client.ts",
    kind: "read",
    status: "completed",
    inputSummary: `${ROOT}/src/net/client.ts`,
    locations: [{ path: `${ROOT}/src/net/client.ts` }],
  } as Tool,
});

const run = (done: boolean, at: number): AcpmuxActivity => ({
  kind: "tool",
  text: "bun test src/net",
  tool: {
    id: "demo-run",
    title: "bun test src/net",
    kind: "execute",
    status: done ? "completed" : "in_progress",
    command: "bun test src/net",
    description: "Run the network tests",
    startedAt: at,
    ...(done
      ? {
          endedAt: at + 1_200,
          exitCode: 0,
          output:
            "bun test v1.3.14\n\nsrc/net/client.test.ts:\n✓ getJSON > returns the parsed body\n✓ getJSON > retries a 503 and returns the next success\n✓ getJSON > gives up after three attempts\n✓ postJSON > does not repeat a POST unless asked\n\n 4 pass\n 0 fail\n 7 expect() calls\nRan 4 tests across 1 file. [212.00ms]",
        }
      : {}),
  },
});

const pending = (item: AcpmuxActivity): AcpmuxActivity =>
  item.tool ? { ...item, tool: { ...item.tool, status: "in_progress" } } : item;

type Step = { after: number; apply: (rows: AcpmuxRow[], at: number) => AcpmuxRow[]; working: boolean };

/** Each step's delay from the one before it (ms) and the rows it leaves. */
function steps(): Step[] {
  const [retry, client, test] = edits();
  const activity = (items: AcpmuxActivity[]) => (rows: AcpmuxRow[], at: number) => {
    const row: AcpmuxRow = {
      id: "demo-activity",
      version: items.length * 2 + items.filter((item) => item.tool?.status === "completed").length,
      at,
      kind: "activity",
      toolCount: items.length,
      items,
    };
    const kept = rows.filter((existing) => existing.id !== row.id);
    return [...kept, row];
  };
  const out: Step[] = [
    {
      after: 0,
      working: true,
      apply: (_rows, at) => [{ id: "demo-user", version: 1, at, kind: "user", text: PROMPT }],
    },
    { after: 900, working: true, apply: activity([pending(read())]) },
    { after: 500, working: true, apply: activity([read()]) },
    { after: 600, working: true, apply: activity([read(), pending(retry!)]) },
    { after: 700, working: true, apply: activity([read(), retry!]) },
    { after: 300, working: true, apply: activity([read(), retry!, pending(client!)]) },
    { after: 800, working: true, apply: activity([read(), retry!, client!]) },
    { after: 300, working: true, apply: activity([read(), retry!, client!, pending(test!)]) },
    { after: 700, working: true, apply: activity([read(), retry!, client!, test!]) },
    { after: 300, working: true, apply: (rows, at) => activity([read(), retry!, client!, test!, run(false, at)])(rows, at) },
    {
      after: 1_300,
      working: true,
      apply: (rows, at) => activity([read(), retry!, client!, test!, run(true, at - 1_300)])(rows, at),
    },
  ];
  // The reply streams in word by word, as the harness's chunks arrive.
  const words = REPLY.split(/(?<= )/);
  for (let count = 1; count <= words.length; count += 3) {
    const text = words.slice(0, count + 2).join("");
    const whole = count + 2 >= words.length;
    out.push({
      after: count === 1 ? 600 : 55,
      working: true,
      apply: (rows, at) => [
        ...rows.filter((row) => row.id !== "demo-reply"),
        {
          id: "demo-reply",
          version: count,
          at: rows.find((row) => row.id === "demo-reply")?.at ?? at,
          kind: "assistant",
          text,
          streaming: true,
          ...(whole ? { textComplete: true } : {}),
        },
      ],
    });
  }
  out.push({
    after: 250,
    working: false,
    apply: (rows, at) => [
      ...rows.map((row) => (row.id === "demo-reply" ? { ...row, streaming: false, version: row.version + 1 } : row)),
      {
        id: "demo-summary",
        version: 1,
        at,
        kind: "turnSummary",
        durationMs: at - (rows[0]?.at ?? at),
        toolCount: 5,
        turnStartedAtMs: rows[0]?.at,
      },
    ],
  });
  return out;
}

export class Trajectory {
  private snapshot = base();
  private timer: ReturnType<typeof setTimeout> | undefined;
  private readonly push: (snapshot: AcpmuxSnapshot) => void;

  constructor(push: (snapshot: AcpmuxSnapshot) => void) {
    this.push = push;
  }

  emit(): void {
    this.push(structuredClone(this.snapshot));
  }

  reset(): void {
    clearTimeout(this.timer);
    this.snapshot = base();
    this.emit();
  }

  /** Plays the turn from its prompt; `onState` hears `working` and then `done`. */
  play(onState?: (state: "working" | "done") => void): void {
    this.reset();
    const all = steps();
    let index = 0;
    onState?.("working");
    const next = () => {
      const step = all[index++];
      if (!step) return onState?.("done");
      const rows = step.apply(this.snapshot.rows, Date.now());
      this.snapshot = { ...this.snapshot, rows, isWorking: step.working };
      this.emit();
      const after = all[index]?.after;
      if (after === undefined) return onState?.("done");
      this.timer = setTimeout(next, after);
    };
    next();
  }

  /** The finished turn at once (a still frame). */
  end(): void {
    clearTimeout(this.timer);
    let rows: AcpmuxRow[] = [];
    let at = Date.now() - 20_000;
    for (const step of steps()) {
      at += step.after;
      rows = step.apply(rows, at);
    }
    this.snapshot = { ...base(), rows, isWorking: false };
    this.emit();
  }
}
