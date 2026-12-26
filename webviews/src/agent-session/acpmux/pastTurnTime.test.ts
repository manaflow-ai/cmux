// l10n-allow-file: test fixture tool titles, not shipped UI.
// A chat whose past is read from its agent (a chat moved to Cloud, an adopted Antigravity or OpenCode chat) gets every
// record at the time it was read, so each old answer said "Worked for 0s". acpmux says such a turn has no time.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { turnView, WORKED, workedLabel } from "./conversation/turns";
import { translate, type Translate } from "./i18n";
import type { AcpmuxSnapshot } from "./model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

type Daemon = { emit: (target: string, step: unknown, at?: number) => void };
const t: Translate = (key, values) => translate(key, values, "en");

/// What the "Worked" line of a past turn says, its records all at one time and its end as `end` has it.
async function worked(end: Record<string, unknown>): Promise<string[]> {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  let shown: AcpmuxSnapshot | undefined;
  const wakes: Array<() => void> = [];
  const until = async (check: () => boolean) => {
    while (!check()) await new Promise<void>((resolve) => wakes.push(resolve));
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      shown = snapshot;
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  const id = mockHost.sessionId!;
  try {
    await until(() => shown?.summary !== undefined);
    const at = Date.now();
    const emit = (step: unknown) => daemon.emit(id, step, at);
    const turn = { turnId: "adopted-0", promptId: "adopted-prompt-0" };
    emit({ mux: "turn_started", msg: { ...turn, client: "adopt" } });
    emit({ mux: "user_message", msg: { ...turn, client: "adopt", text: "find the retry" } });
    for (const n of [1, 2, 3, 4]) {
      const call = { toolCallId: `past-${n}`, title: `Read file ${n}`, kind: "read" };
      emit({ update: { sessionUpdate: "tool_call", ...call, status: "in_progress" } });
      emit({ update: { sessionUpdate: "tool_call_update", ...call, status: "completed" } });
    }
    emit({ update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "It is in upload.ts." } } });
    emit({ mux: "turn_end", msg: { ...turn, stopReason: "end_turn", ...end } });
    emit({ mux: "turn_result", msg: { ...turn, status: "completed", stopReason: "end_turn", ...end } });
    await until(() => Boolean(shown?.rows.some((row) => row.id === "summary-adopted-0" && row.seq !== undefined)));
    const rows = shown!.rows.slice(shown!.rows.findIndex((row) => row.text === "find the retry"));
    return turnView(rows, new Set(), { agentFamily: "claude" })
      .filter((row) => row.kind === WORKED || row.kind === "turnSummary")
      .map((row) => workedLabel(t, row));
  } finally {
    client.close();
  }
}

test("a past turn with no recorded time says what it did, never that it took 0 s", async () => {
  const lines = await worked({ untimed: true });
  expect(lines.length).toBeGreaterThan(0);
  expect(lines.join("\n")).not.toContain("Worked for");
  expect(lines[0]).toBe("4 tool calls");
});

test("a turn acpmux timed keeps its time", async () => {
  expect((await worked({})).join("\n")).toContain("Worked for");
});
