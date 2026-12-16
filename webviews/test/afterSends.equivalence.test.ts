// l10n-allow-file: differential property-based equivalence test fixtures, not shipped UI.
import { expect, test } from "bun:test";
import { awaitsPermission, isDraftCall, isRunning } from "../src/agent-session/acpmux/conversation/toolGroups";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { sentByPerson } from "../src/agent-session/acpmux/model";
import { AFTER_SEND, afterSends } from "../src/agent-session/acpmux/conversation/turns";

type ActivityItem = NonNullable<AcpmuxRow["items"]>[number];
type Tool = NonNullable<ActivityItem["tool"]>;

// Independent verbatim reference oracle (pre-optimization O(K * N) scan + splice implementation).

function refKeepsOwnRow(_tool: Tool | undefined): boolean {
  return false;
}

function refSentTime(row: AcpmuxRow, clockOffset: number): number {
  return row.delivery?.sentAt !== undefined ? row.delivery.sentAt - clockOffset : row.at;
}

function refGoingAt(item: ActivityItem, sentAt: number): boolean {
  if (item.tool) return isRunning(item.tool) || (item.tool.endedAt !== undefined && item.tool.endedAt > sentAt);
  return item.kind === "thought" && item.endedAt !== undefined && item.endedAt > sentAt;
}

function refMixVersion(a: number, b: number): number {
  return (a * 1_009 + b * 7 + 1) % 2_147_483_647;
}

function refLinedAt(rows: readonly AcpmuxRow[], at: number, sentAt: number): ActivityItem | undefined {
  for (let before = at - 1; before >= 0; before -= 1) {
    const row = rows[before]!;
    if (row.kind === "user" && !row.incoming) return undefined;
    if (row.kind !== "activity") continue;
    const items = row.items ?? [];
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const item = items[index]!;
      const tool = item.tool;
      if (!tool || tool.kind !== "execute" || isDraftCall(tool) || awaitsPermission(tool) || refKeepsOwnRow(tool))
        continue;
      if (!refGoingAt(item, sentAt)) continue;
      return item;
    }
  }
  return undefined;
}

function refAfterSends(rows: AcpmuxRow[], clockOffset = 0): AcpmuxRow[] {
  let out: AcpmuxRow[] | undefined;
  let emptied: Set<AcpmuxRow> | undefined;
  for (let at = 1; at < (out ?? rows).length; at += 1) {
    const list = out ?? rows;
    const sent = list[at]!;
    const note = sent.kind === "backgroundTask";
    if (!note && (sent.kind !== "user" || !sentByPerson(sent) || sent.failed)) continue;
    const sentAt = refSentTime(sent, clockOffset);
    const lined = note ? refLinedAt(list, at, sentAt) : undefined;
    if (note && !lined) continue;
    const goes = (item: ActivityItem) => (lined ? item === lined : refGoingAt(item, sentAt));
    const moved: ActivityItem[] = [];
    let source: AcpmuxRow | undefined;
    const members: string[] = [];
    let version = 0;
    for (let before = 0; before < at; before += 1) {
      const row = list[before]!;
      if (row.kind !== "activity" || !row.items?.some(goes)) continue;
      out ??= [...rows];
      const stays = row.items.filter((item) => !goes(item));
      moved.push(...row.items.filter(goes));
      source ??= row;
      for (const id of row.joined ?? [row.id]) if (!members.includes(id)) members.push(id);
      version = refMixVersion(version, row.version);
      const kept = {
        ...row,
        items: stays,
        version: refMixVersion(row.version, stays.length),
      };
      if (!stays.some((item) => item.tool || item.kind === "thought")) (emptied ??= new Set()).add(kept);
      out[before] = kept;
    }
    if (!source) continue;
    out!.splice(at + 1, 0, {
      ...source,
      id: `${source.id.split(AFTER_SEND)[0]}${AFTER_SEND}${sent.id}`,
      joined: members,
      items: moved,
      version: refMixVersion(version, moved.length),
      ...(source.toolCount !== undefined && {
        toolCount: moved.filter((item) => item.tool).length,
      }),
    });
  }
  return out ? (emptied?.size ? out.filter((row) => !emptied!.has(row)) : out) : rows;
}

class Rng {
  private s: number;
  constructor(seed: number) {
    this.s = seed >>> 0 || 1;
  }
  next(): number {
    let x = this.s;
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    this.s = x >>> 0;
    return this.s;
  }
  int(max: number): number {
    return this.next() % max;
  }
  bool(pNum = 1, pDen = 2): boolean {
    return this.int(pDen) < pNum;
  }
}

function genConversation(seed: number, len: number, mode: "monotonic" | "skewed" | "adversarial"): AcpmuxRow[] {
  const rng = new Rng(seed);
  const rows: AcpmuxRow[] = [];
  let clock = 1000;
  for (let i = 0; i < len; i += 1) {
    if (mode === "monotonic") {
      clock += 100 + rng.int(400);
    } else if (mode === "skewed") {
      clock += rng.int(1000) - 350;
    } else {
      // Completely adversarial: reverse/duplicate/wildly overlapping timestamps
      clock = 5000 - i * 80 + rng.int(600);
    }

    const roll = rng.int(10);
    if (roll < 2) {
      // Person prompt, failed prompt, or incoming agent prompt
      const incoming = rng.bool(1, 4);
      const failed = !incoming && rng.bool(1, 5);
      const hasDelivery = rng.bool(1, 2);
      rows.push({
        id: `u-${i}`,
        kind: "user",
        version: 1 + rng.int(5),
        at: clock,
        text: `msg ${i}`,
        ...(incoming && { incoming: { kind: "message", from: "peer" } as AcpmuxRow["incoming"] }),
        ...(failed && { failed: true }),
        ...(hasDelivery && { delivery: { sentAt: clock + rng.int(200) - 100 } as AcpmuxRow["delivery"] }),
      });
    } else if (roll === 2) {
      rows.push({
        id: `bg-${i}`,
        kind: "backgroundTask",
        version: 1 + rng.int(5),
        at: clock,
      });
    } else if (roll === 3) {
      rows.push({
        id: `a-${i}`,
        kind: "assistant",
        version: 1 + rng.int(5),
        at: clock,
        text: `reply ${i}`,
      });
    } else {
      const itemCount = rng.int(6);
      const items: ActivityItem[] = [];
      let toolCount = 0;
      for (let k = 0; k < itemCount; k += 1) {
        const kindRoll = rng.int(5);
        if (kindRoll === 0) {
          items.push({
            kind: "thought",
            text: `think ${i}-${k}`,
            ...(rng.bool(3, 4) && { endedAt: clock + rng.int(2500) - 500 }),
          });
        } else if (kindRoll === 1) {
          // Non-tool, non-thought item (tests `staysHasToolOrThought` emptying rule)
          items.push({ kind: "status", text: `note ${i}-${k}` } as unknown as ActivityItem);
        } else {
          toolCount += 1;
          const running = rng.bool(1, 4);
          const draft = running && rng.bool(1, 4);
          const perm = running && !draft && rng.bool(1, 4);
          const tKinds = ["execute", "read", "edit", "question", "plan_exit"];
          const tKind = tKinds[rng.int(tKinds.length)]!;
          items.push({
            kind: "tool",
            text: draft ? " " : `call ${i}-${k}`,
            tool: {
              id: `c-${i}-${k}`,
              title: draft ? " " : `call ${i}-${k}`,
              kind: tKind,
              status: running ? (draft || perm ? "pending" : "in_progress") : "completed",
              startedAt: clock,
              ...(!running && rng.bool(4, 5) && { endedAt: clock + rng.int(3000) - 400 }),
              ...(perm && { permission: { requestId: `p-${i}-${k}` } as unknown as Tool["permission"] }),
            },
          });
        }
      }
      const hasJoined = rng.bool(1, 3);
      rows.push({
        id: `act-${i}`,
        kind: "activity",
        version: 1 + rng.int(10),
        at: clock,
        items,
        ...(hasJoined && { joined: [`act-${i}`, `joined-${rng.int(6)}`] }),
        ...(rng.bool(1, 2) && { toolCount }),
      });
    }
  }
  return rows;
}

test("afterSends matches reference oracle across 500 randomized monotonic, skewed, and adversarial conversations", () => {
  const modes: ("monotonic" | "skewed" | "adversarial")[] = ["monotonic", "skewed", "adversarial"];
  for (let trial = 0; trial < 500; trial += 1) {
    const mode = modes[trial % modes.length]!;
    const len = (trial % 45) + 1;
    const clockOffset = (trial % 7) * 50 - 150;
    const rows = genConversation(trial * 7919 + 17, len, mode);
    const expected = refAfterSends(rows, clockOffset);
    const actual = afterSends(rows, clockOffset);
    expect(actual).toEqual(expected);
    if (expected === rows) {
      expect(actual).toBe(rows);
    }
    // Untouched rows must preserve exact object identity (`===`).
    const rowSet = new Set(rows);
    for (let i = 0; i < expected.length; i += 1) {
      if (rowSet.has(expected[i]!)) {
        expect(actual[i]).toBe(expected[i]);
      }
    }
  }
});

test("afterSends preserves exact semantics for chained re-splits, backgroundTask barriers, and shared items", () => {
  const sharedExec: ActivityItem = {
    kind: "tool",
    text: "Run shared",
    tool: { id: "c-shared", title: "Run shared", kind: "execute", status: "in_progress", startedAt: 100 },
  };
  const rows: AcpmuxRow[] = [
    { id: "act-0", kind: "activity", version: 2, at: 100, items: [sharedExec], toolCount: 1 },
    { id: "bg-1", kind: "backgroundTask", version: 1, at: 200 },
    { id: "u-2", kind: "user", version: 1, at: 300, text: "steer 1" },
    { id: "bg-3", kind: "backgroundTask", version: 1, at: 400 },
    { id: "u-4", kind: "user", version: 1, at: 500, text: "failed", failed: true },
    { id: "bg-5", kind: "backgroundTask", version: 1, at: 600 },
    { id: "u-6", kind: "user", version: 1, at: 700, text: "steer 2" },
  ];
  expect(afterSends(rows)).toEqual(refAfterSends(rows));
});
