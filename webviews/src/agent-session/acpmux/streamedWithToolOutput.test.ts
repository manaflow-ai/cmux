// l10n-allow-file: fixture command output and reply text, not shipped UI.
// A reply that streams while a command prints changes two rows a snapshot (direct.ts `emitInFrame`
// draws both records in one frame): each row draws its own store and the pane keeps what it drew
// (streamedOnly.ts `streamedWithToolOutput`). Every such chunk redrew the whole pane under the
// composer typing bench's L1 load (322 of 322). Leo: "improve performance (chat, everything related)".
import { expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "../../chat/transcript/model";
import { drewStreamingRow, setStreamingRowBlocked } from "../../chat/transcript/streamingRow";
import { streamedWithToolOutput } from "./streamedOnly";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
const call = (output: string, extra: Partial<Tool> = {}): AcpmuxActivity => ({
  kind: "tool",
  text: "Run bun test",
  tool: {
    id: "call-1",
    title: "Run bun test",
    kind: "execute",
    status: "in_progress",
    command: "bun test",
    output,
    ...extra,
  },
});
const activity = (item: AcpmuxActivity, version = 1): AcpmuxRow => ({
  id: "activity-1",
  version,
  at: 1,
  kind: "activity",
  toolCount: 1,
  items: [item],
  streaming: true,
});
const reply = (text: string, version = 1): AcpmuxRow => ({
  id: "assistant-1",
  version,
  at: 2,
  kind: "assistant",
  text,
  streaming: true,
});
const prompt: AcpmuxRow = { id: "user-1", version: 1, at: 0, kind: "user", text: "run the tests" };
const sessions: never[] = [];
const snapshot = (rows: AcpmuxRow[]): AcpmuxSnapshot =>
  ({ type: "snapshot", protocolVersion: 1, rows, sessions }) as unknown as AcpmuxSnapshot;

test("a chunk of the reply and a command's output in one snapshot draw through their rows", () => {
  const drawn = snapshot([prompt, activity(call("pass 1\n")), reply("Running")]);
  drewStreamingRow("assistant-1", "Running");
  const next = snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), reply("Running the", 2)]);
  expect(streamedWithToolOutput(drawn, drawn, next)).toEqual({
    at: 2,
    call: { id: "call-1", output: "pass 1\npass 2\n", before: "pass 1\n" },
  });
  // The next chunk: the pane still holds `drawn`, the call is judged against the snapshot before.
  const after = snapshot([prompt, activity(call("pass 1\npass 2\npass 3\n"), 3), reply("Running the tests", 3)]);
  expect(streamedWithToolOutput(drawn, next, after)).toEqual({
    at: 2,
    call: { id: "call-1", output: "pass 1\npass 2\npass 3\n", before: "pass 1\npass 2\n" },
  });
  // The reply alone, once the call's drawn row is behind.
  const text = snapshot([prompt, after.rows[1]!, reply("Running the tests now", 4)]);
  expect(streamedWithToolOutput(drawn, after, text)).toEqual({ at: 2, call: undefined });
});

test("anything else goes through the pane", () => {
  const drawn = snapshot([prompt, activity(call("pass 1\n")), reply("Running")]);
  drewStreamingRow("assistant-1", "Running");
  const cases: [string, AcpmuxSnapshot][] = [
    ["the call alone (toolOutputOnly's)", snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), drawn.rows[2]!])],
    ["a replaced reply", snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), reply("Stopped", 2)])],
    [
      "a call that ended",
      snapshot([prompt, activity(call("pass 1\npass 2\n", { status: "completed" }), 2), reply("Running the", 2)]),
    ],
    [
      "a link in the output",
      snapshot([prompt, activity(call("pass 1\nhttp://localhost:5173/\n"), 2), reply("Running the", 2)]),
    ],
    [
      "another row",
      snapshot([{ ...prompt, text: "run them" }, activity(call("pass 1\npass 2\n"), 2), reply("Running the", 2)]),
    ],
    ["a new row", snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), reply("Running the", 2), prompt])],
    [
      "another field",
      {
        ...snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), reply("Running the", 2)]),
        isWorking: true,
      } as AcpmuxSnapshot,
    ],
  ];
  for (const [name, next] of cases) expect(streamedWithToolOutput(drawn, drawn, next), name).toBeUndefined();
  // A reply the transcript drew shaped (not as the client holds it).
  drewStreamingRow("assistant-1", "Run");
  expect(
    streamedWithToolOutput(
      drawn,
      drawn,
      snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), reply("Running the", 2)]),
    ),
  ).toBeUndefined();
  // A view that reads the reply from the pane's rows is open.
  drewStreamingRow("assistant-1", "Running");
  setStreamingRowBlocked(true, "test");
  expect(
    streamedWithToolOutput(
      drawn,
      drawn,
      snapshot([prompt, activity(call("pass 1\npass 2\n"), 2), reply("Running the", 2)]),
    ),
  ).toBeUndefined();
  setStreamingRowBlocked(false, "test");
});
