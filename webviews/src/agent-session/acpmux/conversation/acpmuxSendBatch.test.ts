// l10n-allow-file: test fixtures (command lines, session names and messages).
// Several messages from one call (acpmuxSends.ts `acpmuxSendBatch`, acpmuxMcpSends.ts): a shell
// function a coordinator batch-sends with, a `for` loop, a `;`/`&&` chain and the acpmux MCP
// send's `messages`, each read as one sent-message row per recipient. Anything else stays a
// command row. The reading is memoized per call snapshot (`acpmuxSendCalls`).
import { beforeEach, describe, expect, test } from "bun:test";
import type { AcpmuxActivity } from "../../../chat/transcript/model";
import { acpmuxMcpSends } from "../../../chat/transcript/conversation/acpmuxMcpSends";
import {
  acpmuxSend,
  acpmuxSendBatch,
  acpmuxSendCalls,
  acpmuxSendCallsParseCountForTests,
  resetAcpmuxSendCallsCacheForTests,
} from "../../../chat/transcript/conversation/acpmuxSends";
import { sendEntries, toolGroups } from "../../../chat/transcript/conversation/toolGroups";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const bash = (command: string, fields: Partial<Tool> = {}): Tool => ({
  id: `toolu_${command.length}`,
  title: command.slice(0, 120),
  kind: "execute",
  status: "completed",
  command,
  ...fields,
});

/// The coordinator's shape from Leo's screenshot (2026-10-30), names made up.
const FUNCTION_BATCH =
  'cd /tmp/coord; s(){ acpmux send --no-wait --from coord "$1" "$(cat "$2")" 2>&1 | tail -1; }; s build-box/nightly escalate-nightly.md; s ci-box/acpmux-owner relay-owner.md';

beforeEach(() => resetAcpmuxSendCallsCacheForTests());

describe("acpmuxSendBatch", () => {
  test("a single send reads as before: one message, its words", () => {
    expect(acpmuxSendBatch("acpmux send --no-wait coord-deputy 'Merged #4182.'")).toEqual({
      sends: [{ target: "coord-deputy", text: "Merged #4182.", noWait: true }],
    });
    const calls = acpmuxSendCalls(bash("acpmux send --no-wait coord-deputy 'Merged #4182.'", { output: "queued" }));
    expect(calls?.map(({ target, text, state }) => ({ target, text, state }))).toEqual([
      { target: "coord-deputy", text: "Merged #4182.", state: "sent" },
    ]);
    // A single send is no batch member: no index, so its row keeps its first key.
    expect(calls?.[0]?.index).toBeUndefined();
  });

  test('a shell function: each call\'s $1 the target, the file its $(cat "$2") reads named', () => {
    // The single-send reader refuses it (two sends); the batch reads both.
    expect(acpmuxSend(FUNCTION_BATCH)).toBeUndefined();
    expect(acpmuxSendBatch(FUNCTION_BATCH)).toEqual({
      sends: [
        { target: "build-box/nightly", file: "escalate-nightly.md", noWait: true },
        { target: "ci-box/acpmux-owner", file: "relay-owner.md", noWait: true },
      ],
    });
    // `function name { … }` and literal prompt arguments.
    expect(
      acpmuxSendBatch('function tell { acpmux send "$1" "$2"; }\ntell a "hello there"\ntell b bye')?.sends,
    ).toEqual([
      { target: "a", text: "hello there", noWait: false },
      { target: "b", text: "bye", noWait: false },
    ]);
  });

  test("each message takes its own line of the output: queued, steered, or acpmux's error", () => {
    const calls = acpmuxSendCalls(
      bash(FUNCTION_BATCH, {
        output: 'queued\nacpmux: no_session: no session matches "ci-box/acpmux-owner"',
        exitCode: 0,
      }),
    );
    expect(
      calls?.map(({ target, state, delivery, index, count }) => ({ target, state, delivery, index, count })),
    ).toEqual([
      { target: "build-box/nightly", state: "sent", delivery: "queued", index: 0, count: 2 },
      { target: "ci-box/acpmux-owner", state: "failed", delivery: undefined, index: 1, count: 2 },
    ]);
    // While the call runs, every message is going out.
    expect(
      acpmuxSendCalls(bash(FUNCTION_BATCH, { id: "running", status: "in_progress" }))?.map((c) => c.state),
    ).toEqual(["sending", "sending"]);
    // A failed call whose output no line can be matched to: not known whether each went.
    expect(
      acpmuxSendCalls(bash(FUNCTION_BATCH, { id: "failed", status: "failed", output: "Exit code 1\nboom" }))?.map(
        (c) => c.state,
      ),
    ).toEqual(["ended", "ended"]);
  });

  test("a for loop: its variable takes each word, in the target and the file's path", () => {
    expect(
      acpmuxSendBatch(
        'for lane in tests docs; do acpmux send --no-wait "$lane" "$(cat "/tmp/briefs/${lane}.md")"; done',
      )?.sends,
    ).toEqual([
      { target: "tests", file: "/tmp/briefs/tests.md", noWait: true },
      { target: "docs", file: "/tmp/briefs/docs.md", noWait: true },
    ]);
    // Over several lines, with bash's `$(<file)`.
    expect(acpmuxSendBatch('for x in p q\ndo\n  acpmux send $x "$(<$x.md)"\ndone')?.sends).toEqual([
      { target: "p", file: "p.md", noWait: false },
      { target: "q", file: "q.md", noWait: false },
    ]);
  });

  test("a ; or && chain of sends", () => {
    expect(
      acpmuxSendBatch("acpmux send a 'one' && acpmux send b 'two'; acpmux send c - <<'EOF'\nthree\nEOF")?.sends.at(-1),
    ).toEqual({ target: "c", text: "three\n", noWait: false });
    expect(
      acpmuxSendBatch("acpmux send a 'one' && acpmux send b 'two'; acpmux send c three")?.sends.map((s) => s.target),
    ).toEqual(["a", "b", "c"]);
    // Other work in the chain is counted, never hidden: it stays behind Raw.
    expect(acpmuxSendBatch("git push && acpmux send a 'pushed' && acpmux send b 'pushed'")?.others).toBe(1);
    // Work a send itself does (a redirect that writes, a substitution that does more than read).
    expect(acpmuxSendBatch("acpmux send a hi > /tmp/out; acpmux send b hi")?.others).toBe(1);
    expect(acpmuxSendBatch('acpmux send a "$(touch /tmp/marker)"; acpmux send b hi')?.others).toBe(1);
  });

  test("what is not known stays a command row: nothing is guessed", () => {
    for (const line of [
      "git status && ls -la",
      'echo "acpmux send x y"',
      'while read lane; do acpmux send "$lane" hi; done < lanes',
      'for lane in $(cat lanes); do acpmux send "$lane" hi; done',
      'acpmux send "$LANE" hi; acpmux send b hi',
      "exit 0; acpmux send a hi; acpmux send b hi",
      "if false; then acpmux send a hi; acpmux send b hi; fi",
      'case "$x" in a) acpmux send a hi;; b) acpmux send b hi;; esac',
      "acpmux send a hi || acpmux send b hi",
      's(){ acpmux send "$1" hi; }; s "$NEXT"',
      "bash -c 'acpmux send a one; acpmux send b two'",
      'acpmux send a "$(acpmux send b x)"',
      "for x in a b; do acpmux send $x hi",
      "s(){ acpmux send a hi",
    ])
      expect(acpmuxSendBatch(line)).toBeUndefined();
    expect(acpmuxSendCalls(bash("git status && ls -la"))).toBeUndefined();
    expect(acpmuxSendCalls(bash('for f in *.md; do wc -l "$f"; done'))).toBeUndefined();
  });

  test("a batch draws one group of sent messages that opens to a row per recipient", () => {
    const call = bash(FUNCTION_BATCH, { output: "queued\nsteered" });
    const groups = toolGroups([{ kind: "tool", text: call.title, tool: call }]);
    // Leo, 2026-11-04: "why arent these collapsed/collapsible".
    expect(groups.map((group) => group.type)).toEqual(["sendGroup"]);
    expect(sendEntries(groups).map((group) => group.send.target)).toEqual(["build-box/nightly", "ci-box/acpmux-owner"]);
  });
});

describe("acpmuxSendCalls is memoized per call snapshot", () => {
  test("a streamed update elsewhere never reads this call's line again", () => {
    const call = bash(FUNCTION_BATCH, { output: "queued\nqueued" });
    const other = bash("bun test", { id: "other", status: "in_progress", output: "" });
    const items = (o: Tool): AcpmuxActivity[] => [
      { kind: "tool", text: call.title, tool: call },
      { kind: "tool", text: o.title, tool: o },
    ];
    toolGroups(items(other));
    const after = acpmuxSendCallsParseCountForTests();
    // Fifty tokens of output on the other call, each a new snapshot of it and of the turn.
    let next = other;
    for (let token = 0; token < 50; token++) {
      next = { ...next, output: `${next.output}x` };
      toolGroups(items(next));
    }
    // Only the changing call is read again, once per token; the batch never.
    expect(acpmuxSendCallsParseCountForTests() - after).toBe(50);
    // A new snapshot of the batch itself (its output changed) is read once.
    acpmuxSendCalls({ ...call, output: "queued\nsteered" });
    expect(acpmuxSendCallsParseCountForTests() - after).toBe(51);
  });
});

describe("acpmuxMcpSends", () => {
  const mcp = (args: unknown, fields: Partial<Tool> = {}): Tool => ({
    id: "toolu_mcp",
    title: "mcp__cmux__acpmux_send",
    kind: "other",
    status: "completed",
    inputSummary: JSON.stringify(args),
    ...fields,
  });

  test("messages merge over the top-level defaults; a file names its path", () => {
    const parts = acpmuxMcpSends(
      mcp({ text: "Rebase on #4182.", messages: [{ to: "tests" }, { to: "docs", file: "/tmp/docs.md" }] }),
    );
    expect(parts?.map(({ target, text, file, state }) => ({ target, text, file, state }))).toEqual([
      { target: "tests", text: "Rebase on #4182.", file: undefined, state: "sent" },
      { target: "docs", text: undefined, file: "/tmp/docs.md", state: "sent" },
    ]);
  });

  test("the result's rows: one per recipient, a tag item one per session it reached", () => {
    const output = JSON.stringify({
      results: [
        { index: 0, to: "tests", target: "01a1aaaa", ok: true, status: "delivered", delivery: "queued" },
        {
          index: 1,
          tag: "area=docs",
          to: "docs-a",
          target: "peer/01a1bbbb",
          ok: true,
          status: "delivered",
          delivery: "next_step",
        },
        { index: 1, tag: "area=docs", to: "docs-b", target: "peer/01a1cccc", ok: false, status: "held", error: "held" },
        // Still in this daemon's outbox: on its way, not "queued behind a turn".
        { index: 0, to: "tests2", target: "01a1dddd", ok: true, status: "queued", delivery: "sending" },
      ],
      sent: 2,
      failed: 1,
    });
    const parts = acpmuxMcpSends(
      mcp(
        {
          messages: [
            { to: "tests", text: "a" },
            { tag: "area=docs", text: "b" },
          ],
        },
        { output },
      ),
    );
    expect(
      parts?.map(({ target, text, state, delivery, index }) => ({ target, text, state, delivery, index })),
    ).toEqual([
      { target: "tests", text: "a", state: "sent", delivery: "queued", index: 0 },
      { target: "docs-a", text: "b", state: "sent", delivery: "delivered", index: 1 },
      { target: "docs-b", text: "b", state: "failed", delivery: undefined, index: 2 },
      { target: "tests2", text: "a", state: "sent", delivery: undefined, index: 3 },
    ]);
    // Each recipient its own row identity, so opening one never opens another.
    expect(new Set(parts?.map((part) => part.index)).size).toBe(4);
  });

  test("the tool's text, which harnesses record: a line per row, then N of M sent", () => {
    const output = [
      "Sent to tests: steered into its running turn: it reads it at its next tool step (promptId p1).",
      "Not sent to perf: no session matches perf",
      "On its way to build-box/docs (delivery d3, promptId p3): this daemon keeps delivering it.",
      "Sent to cloud: queued behind its running turn: it reads it when that turn ends (promptId p4).",
      "3 of 4 sent.",
    ].join("\n");
    const parts = acpmuxMcpSends(
      mcp(
        {
          messages: [
            { to: "tests", text: "a" },
            { to: "perf", text: "b" },
            { to: "build-box/docs", file: "/tmp/c.md" },
            { to: "cloud", text: "d" },
          ],
        },
        { output },
      ),
    );
    expect(parts?.map(({ target, text, file, state, delivery }) => ({ target, text, file, state, delivery }))).toEqual([
      { target: "tests", text: "a", file: undefined, state: "sent", delivery: "delivered" },
      { target: "perf", text: "b", file: undefined, state: "failed", delivery: undefined },
      { target: "build-box/docs", text: undefined, file: "/tmp/c.md", state: "sent", delivery: undefined },
      { target: "cloud", text: "d", file: undefined, state: "sent", delivery: "queued" },
    ]);
    // A whole result envelope (content, structuredContent, isError) reads the same.
    const envelope = JSON.stringify({
      content: [{ type: "text", text: "Not sent (messages[0]): to or tag is required\n0 of 1 sent." }],
      structuredContent: {
        results: [{ index: 0, ok: false, status: "failed", error: "to or tag is required" }],
        sent: 0,
        failed: 1,
      },
      isError: true,
    });
    expect(
      acpmuxMcpSends(mcp({ messages: [{ to: "x", text: "y" }] }, { output: envelope, status: "failed" }))?.[0]?.state,
    ).toBe("failed");
  });

  test("the first shape's JSON names a routing key: the row keeps the to asked for", () => {
    const output = JSON.stringify({
      deliveryId: "d",
      target: "peer/01a1aaaa",
      status: "delivered",
      delivery: "queued",
    });
    expect(acpmuxMcpSends(mcp({ to: "build-box/tests", file: "/tmp/b.md" }, { output }))?.[0]).toMatchObject({
      target: "build-box/tests",
      delivery: "queued",
      state: "sent",
    });
    // The tool's bare name is read too.
    expect(acpmuxMcpSends({ ...mcp({ to: "a", file: "/tmp/a.md" }), title: "acpmux_send" })?.[0]?.target).toBe("a");
  });

  test("1024 messages retain every body and result beyond the former item cap", () => {
    const messages = Array.from({ length: 1024 }, (_, index) => ({
      to: `recipient-${index}`,
      text: `body-${index}\n${"x".repeat(4096)}`,
    }));
    const output = JSON.stringify({
      results: messages.map(({ to }, index) => ({ index, to, ok: index !== 1023, delivery: "queued" })),
    });
    const parts = acpmuxMcpSends(mcp({ messages }, { output }));
    expect(parts).toHaveLength(messages.length);
    for (const [index, message] of messages.entries()) {
      expect(parts![index]).toMatchObject({
        target: message.to,
        text: message.text,
        index,
        count: messages.length,
        state: index === 1023 ? "failed" : "sent",
      });
    }
  });

  test("1025 tag recipients retain structured and text receipts beyond the former row cap", () => {
    const targets = Array.from({ length: 1025 }, (_, index) => `recipient-${index}`);
    const outputs = [
      JSON.stringify({ results: targets.map((to) => ({ index: 0, to, ok: true })) }),
      targets.map((to) => `Sent to ${to}: steered into its running turn.`).join("\n"),
    ];
    for (const output of outputs) {
      const parts = acpmuxMcpSends(mcp({ tag: "area=docs", text: "hello" }, { output }));
      expect(parts?.map((part) => part.target)).toEqual(targets);
      expect(parts?.at(-1)).toMatchObject({ text: "hello", index: 1024, count: targets.length });
    }
  });

  test("an MCP error result with no per-recipient rows marks every message failed", () => {
    const messages = Array.from({ length: 65 }, (_, index) => ({ to: `recipient-${index}`, text: "hi" }));
    const output = JSON.stringify({
      isError: true,
      content: [{ type: "text", text: "acpmux_send reaches at most 64 sessions; nothing was sent." }],
    });
    const parts = acpmuxMcpSends(mcp({ messages }, { output }));
    expect(parts).toHaveLength(65);
    expect(parts!.every((part) => part.state === "failed")).toBe(true);
  });

  test("an unchanged large MCP send is parsed once; changed receipts invalidate the memo", () => {
    const tool = mcp({
      messages: Array.from({ length: 1024 }, (_, index) => ({ to: `recipient-${index}`, text: "hi" })),
    });
    const parse = JSON.parse;
    let reads = 0;
    JSON.parse = (source, reviver) => {
      if (source === tool.inputSummary) reads += 1;
      return parse(source, reviver);
    };
    try {
      for (let token = 0; token < 50; token += 1) acpmuxMcpSends(tool);
      expect(reads).toBe(1);
      tool.status = "failed";
      expect(acpmuxMcpSends(tool)?.at(-1)?.state).toBe("failed");
      tool.output = JSON.stringify({ results: [{ index: 1023, to: "recipient-1023", ok: true, delivery: "queued" }] });
      expect(acpmuxMcpSends(tool)?.[0]).toMatchObject({ target: "recipient-1023", state: "sent", delivery: "queued" });
    } finally {
      JSON.parse = parse;
    }
  });

  test("the first shape with a file: its result line, sent or not", () => {
    const sent = acpmuxMcpSends(
      mcp({ to: "tests", file: "/tmp/b.md" }, { output: "Sent to tests: it started a turn with it (promptId p)." }),
    );
    expect(sent?.map(({ target, file, state }) => ({ target, file, state }))).toEqual([
      { target: "tests", file: "/tmp/b.md", state: "sent" },
    ]);
    const refused = acpmuxMcpSends(
      mcp(
        { to: "tests", file: "/tmp/b.md" },
        { status: "failed", output: "Not sent to tests (delivery d1): session stopped" },
      ),
    );
    expect(refused?.[0]?.state).toBe("failed");
  });

  test("the first shape stays agentMessages.ts's card; other tools are not sends", () => {
    expect(acpmuxMcpSends(mcp({ to: "tests", text: "hi" }))).toBeUndefined();
    expect(
      acpmuxMcpSends({ ...mcp({ messages: [{ to: "a", text: "b" }] }), title: "mcp__gmail__send" }),
    ).toBeUndefined();
    // A file alone (the first shape with `file`) is a send row naming it.
    expect(acpmuxMcpSends(mcp({ to: "tests", file: "/tmp/b.md" }))?.[0]).toMatchObject({
      target: "tests",
      file: "/tmp/b.md",
    });
  });
});
