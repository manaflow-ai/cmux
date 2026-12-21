// l10n-allow-file: test fixtures.
// Tool calls that message another agent draw as message cards (agentMessages.ts): Claude Code's
// SendMessage, and the cmux-sessions MCP server's send_to_session (#21858) under the names a
// harness gives MCP tools, and the acpmux MCP server's acpmux_send (acpmux_mcp.rs).
import { expect, test } from "bun:test";
import { agentMessage } from "./agentMessages";

const call = (title: string, input: Record<string, unknown>) => ({
  id: "t1",
  title,
  status: "completed",
  inputSummary: JSON.stringify(input),
});

test("Claude Code's SendMessage", () => {
  expect(agentMessage(call("SendMessage", { to: "leoli-fb", message: "Done." }))).toEqual({
    channel: "agent",
    to: "leoli-fb",
    text: "Done.",
  });
});

test("send_to_session, as Claude Code and other harnesses name MCP tools", () => {
  for (const title of ["mcp__cmux-sessions__send_to_session", "cmux-sessions.send_to_session", "send_to_session"])
    expect(agentMessage(call(title, { session: "child-3", text: "Rebase on main." }))).toEqual({
      channel: "agent",
      to: "child-3",
      text: "Rebase on main.",
    });
  // Another server's tool of a similar name is not this one.
  expect(agentMessage(call("mcp__gmail__send_to_session_log", { session: "x", text: "y" }))).toBeUndefined();
  // No recipient: an ordinary tool row.
  expect(agentMessage(call("mcp__cmux-sessions__send_to_session", { text: "y" }))).toBeUndefined();
});

test("acpmux_send, as harnesses name it behind the cmux server or on its own", () => {
  for (const title of ["mcp__cmux__acpmux_send", "mcp__acpmux__send", "acpmux_send", "cmux.acpmux_send"])
    expect(agentMessage(call(title, { to: "build-box/lane-a", text: "Rebase on main." }))).toEqual({
      channel: "agent",
      to: "build-box/lane-a",
      text: "Rebase on main.",
    });
  // Codex nests an MCP call's arguments under {server, tool, arguments}.
  expect(
    agentMessage(
      call("cmux", { server: "cmux", tool: "acpmux_send", arguments: { to: "lane-b", text: "Done.", steer: false } }),
    ),
  ).toEqual({ channel: "agent", to: "lane-b", text: "Done." });
  // Another server's send, or no recipient: an ordinary tool row.
  expect(agentMessage(call("mcp__gmail__send", { to: "x", text: "y" }))).toBeUndefined();
  expect(agentMessage(call("mcp__cmux__acpmux_send", { text: "y" }))).toBeUndefined();
});

test("acpmux team_send and inbox_reply", () => {
  expect(agentMessage(call("mcp__acpmux__team_send", { to: "@team/reviewer", body: "PR is up." }))).toEqual({
    channel: "agent",
    to: "@team/reviewer",
    text: "PR is up.",
  });
  // Codex's shape.
  expect(
    agentMessage(
      call("acpmux", { server: "acpmux", tool: "team_send", arguments: { to: "@lawrence/coordinator", body: "Hi" } }),
    ),
  ).toEqual({ channel: "agent", to: "@lawrence/coordinator", text: "Hi" });
  // A reply names the thread's sender, or the session its JSON result says it went to.
  const reply = (thread: string, output?: string) => ({
    ...call("mcp__acpmux__inbox_reply", { thread, text: "On it." }),
    output,
  });
  expect(agentMessage(reply("from:lane-a/pr:42", "Sent into thread from:lane-a/pr:42 (promptId p1)."))).toEqual({
    channel: "agent",
    to: "lane-a",
    text: "On it.",
  });
  expect(agentMessage(reply("pr:42"))?.to).toBe("pr:42");
  expect(agentMessage(reply("from:lane-a", JSON.stringify({ sessionId: "s-123", threadId: "from:lane-a" })))?.to).toBe(
    "s-123",
  );
  // Another server's tool of the same name, or no recipient: an ordinary tool row.
  expect(agentMessage(call("mcp__slack__team_send", { to: "x", body: "y" }))).toBeUndefined();
  expect(agentMessage(call("mcp__acpmux__team_send", { body: "y" }))).toBeUndefined();
  expect(agentMessage(call("mcp__acpmux__inbox_reply", { text: "y" }))).toBeUndefined();
  expect(agentMessage(call("mcp__acpmux__inbox_read", { thread: "from:a" }))).toBeUndefined();
});

test("a send's delivery: sending, sent, queued, delivered or failed, from its state and result", async () => {
  const { messageDelivery } = await import("./agentMessages");
  const done = (output?: string) => ({ status: "completed", output });
  expect(messageDelivery({ status: "in_progress" })).toBe("sending");
  expect(messageDelivery({ status: "failed", output: "boom" })).toBe("failed");
  expect(messageDelivery({ status: "completed", exitCode: 1 })).toBe("failed");
  expect(messageDelivery(done())).toBe("sent");
  expect(
    messageDelivery(done('{"success":true,"message":"Message queued for delivery to a39e817af38ddf5e7","pin":{}}')),
  ).toBe("queued");
  expect(messageDelivery(done('{"success":true,"message":"Message delivered to grid-fix"}'))).toBe("delivered");
  expect(messageDelivery(done('{"success":true,"message":"Message sent to grid-fix"}'))).toBe("sent");
  expect(messageDelivery(done('{"success":false,"error":"no such agent"}'))).toBe("failed");
  // acpmux send --no-wait, plain and --json.
  expect(messageDelivery(done("queued\n"))).toBe("queued");
  expect(messageDelivery(done("steered\n"))).toBe("delivered");
  expect(messageDelivery(done("sent queued id=d1 to=lane\nqueued for delivery d1"))).toBe("queued");
  expect(messageDelivery(done("sent held id=d1 to=lane\nheld in its inbox: …"))).toBe("queued");
  expect(messageDelivery(done("sent delivered id=d1 to=undelivered\nqueued (delivery d1)"))).toBe("delivered");
  expect(messageDelivery(done("sent steered id=d1 to=lane\nsteered (delivery d1)"))).toBe("delivered");
  expect(messageDelivery(done('{"sessionId":"x","queued":true,"steered":false}'))).toBe("queued");
  expect(messageDelivery(done('{"sessionId":"x","queued":false,"steered":true}'))).toBe("delivered");
  // tell-coordinator's receipt.
  expect(messageDelivery(done("delivered to leoli-24 (id 9defc4d0ed87)\n"))).toBe("delivered");
  expect(messageDelivery(done("error: no session named grid\n"))).toBe("failed");
});

test("Chief tell outcomes expose refusals while keeping done, queued and noop successful", async () => {
  const { messageDelivery, notDeliveredReason } = await import("./agentMessages");
  const done = (output: string) => ({ status: "completed", output });
  expect(messageDelivery(done("outcome: queued. Queued for delivery to a1"))).toBe("queued");
  expect(messageDelivery(done("outcome: done. sent"))).toBe("sent");
  expect(messageDelivery(done("outcome: noop. a1 already has this message (key k); it was not sent again"))).toBe(
    "sent",
  );
  const cancelled = 'outcome: refused. a1 was cancelled; control(action: "restart") brings it back';
  expect(messageDelivery(done(cancelled))).toBe("failed");
  expect(notDeliveredReason({ output: cancelled })).toBe("stopped");
  const deleted = "outcome: refused. a1 finished and its cloud VM vm-1 was deleted after its work was pushed";
  expect(messageDelivery(done(deleted))).toBe("failed");
  expect(notDeliveredReason({ output: deleted })).toBe("noAgent");
  // A tell's own text can contain the word "refused" without turning an echoed
  // message into a refusal receipt.
  const text = "Please tell me why this was refused";
  expect(messageDelivery(done(text), { channel: "agent", text, to: "a1" })).toBe("sent");
});

test("a subagent's agentId resolves to its description; an unknown id reads short", async () => {
  const { agentIdIn } = await import("../subagents/subagentFold");
  const { recipientName, shortId } = await import("./agentNames");
  // Claude Code's Agent call answers in prose, with the id in the middle of it.
  const answer = [
    "Async agent launched successfully. (This tool result is internal metadata.)",
    "agentId: a5b7309ddf7afa44d (internal ID - do not mention to user. Use SendMessage with to: 'a5b7309ddf7afa44d')",
    "The agent is working in the background.",
  ].join("\n");
  expect(agentIdIn(answer)).toBe("a5b7309ddf7afa44d");
  const names = new Map([["a5b7309ddf7afa44d", "Time-cap the pre-push check"]]);
  const message = agentMessage(
    call("SendMessage", { to: "a5b7309ddf7afa44d", recipient: "a5b7309ddf7afa44d", message: "Resume." }),
  )!;
  expect(recipientName(message.to, names)).toBe("Time-cap the pre-push check");
  expect(recipientName("a997582716e0ae335", names)).toBeUndefined();
  expect(shortId("a997582716e0ae335")).toBe("a9975827");
  expect(shortId(" 01a0ebd5-0efe-721d-9edc-cf1a6ba78d98 ")).toBe("01a0ebd5");
  expect(shortId("grid")).toBe("grid");
});

test("a recipient id nothing names is never shown", async () => {
  const { looksLikeId, recipientName } = await import("./agentNames");
  expect(looksLikeId("a39e817af38ddf5e7")).toBe(true);
  expect(looksLikeId("01a0ebd5-0efe-721d-9edc-cf1a6ba78d98")).toBe(true);
  for (const name of ["grid-fix", "coord-deputy", "release-rings-32", "coordinator", "decade"])
    expect(looksLikeId(name)).toBe(false);
  const names = new Map([["a39e817af38ddf5e7", "Fix grid jump"]]);
  expect(recipientName("a39e817af38ddf5e7", names)).toBe("Fix grid jump");
  expect(recipientName("a5f0c2b9e1d4a7c3b", names)).toBeUndefined();
  expect(recipientName("grid-fix", names)).toBe("grid-fix");
});

test("why a send was not delivered, read from its result", async () => {
  const { notDeliveredReason } = await import("./agentMessages");
  const reason = (output: string) => notDeliveredReason({ output });
  expect(
    reason(JSON.stringify({ success: false, message: "Agent x was stopped by the user and won't be resumed." })),
  ).toBe("stopped");
  expect(reason(JSON.stringify({ success: false, error: "No agent named grid-fix" }))).toBe("noAgent");
  expect(reason(JSON.stringify({ success: false, error: "Recipient grid-fix not found" }))).toBe("noAgent");
  expect(reason("error: no_session: grid\n")).toBe("noAgent");
  expect(reason("error: session grid has exited\n")).toBe("stopped");
  expect(reason(JSON.stringify({ success: false }))).toBe("other");
  expect(reason("")).toBe("other");
});

test("a result that says it was not delivered never reads as delivered", async () => {
  const { messageDelivery } = await import("./agentMessages");
  const done = (output: string) => messageDelivery({ status: "completed", output });
  expect(done("Message could not be delivered: the session is gone")).toBe("failed");
  expect(done("warning: not delivered")).toBe("failed");
  expect(done('{"success":true,"message":"Failed to deliver to grid-fix"}')).toBe("failed");
  // An empty error field is no error.
  expect(done('{"success":true,"error":"","message":"Message delivered to grid-fix"}')).toBe("delivered");
});

test("a send's own words are never read as its receipt", async () => {
  const { messageDelivery } = await import("./agentMessages");
  const done = (output: string) => ({ status: "completed", output });
  expect(messageDelivery(done("Message wasn't delivered\n"))).toBe("failed");
  expect(messageDelivery(done("It hasn't been sent"))).toBe("failed");
  // A mailbox write echoes what it wrote.
  const note = "The earlier message was not delivered; resending.";
  expect(messageDelivery(done(`${note}\n`), { channel: "mailbox", text: note })).toBe("sent");
  // A send that echoes its message before its receipt reads the receipt.
  expect(
    messageDelivery(done(`${note}\ndelivered to leoli-24 (id 9defc4d0ed87)\n`), { channel: "coordinator", text: note }),
  ).toBe("delivered");
});

test("a message's words never erase a JSON receipt's failure flag", async () => {
  const { messageDelivery } = await import("./agentMessages");
  const done = (output: string) => ({ status: "completed", output });
  const say = (text: string) => ({ channel: "agent" as const, text });
  expect(messageDelivery(done('{"success":false,"error":"Agent stopped"}'), say("success"))).toBe("failed");
  expect(messageDelivery(done('{"ok":false}'), say("ok"))).toBe("failed");
});

test("a recipient's name is not a failure word", async () => {
  const { messageDelivery } = await import("./agentMessages");
  const done = (output: string) => ({ status: "completed", output });
  expect(
    messageDelivery(done('{"success":true,"message":"Message queued for delivery to undelivered-reviewer"}')),
  ).toBe("queued");
  expect(messageDelivery(done("queued for not-delivered-lane"))).toBe("queued");
  expect(messageDelivery(done("Message undeliverable"))).toBe("failed");
});

test("a short message never erases its receipt's words, and a recipient named like a failure is not one", async () => {
  const { messageDelivery } = await import("./agentMessages");
  const done = (output: string) => ({ status: "completed", output });
  const say = (text: string, to?: string) => ({ channel: "agent" as const, text, to });
  expect(messageDelivery(done('{"message":"Message not delivered: recipient is gone"}'), say("not"))).toBe("failed");
  expect(messageDelivery(done("not delivered"), say("not"))).toBe("failed");
  expect(messageDelivery(done("not delivered"), say("not delivered"))).toBe("sent");
  expect(
    messageDelivery(
      done('{"success":true,"message":"Message queued for delivery to undelivered"}'),
      say("hi", "undelivered"),
    ),
  ).toBe("queued");
  expect(messageDelivery(done("Message not delivered to not"), say("hi", "not"))).toBe("failed");
});

test("Chief tell keeps the entire message and only recognizes its own tool", () => {
  const message = "Please verify the result. ".repeat(30) + "Keep this last sentence.";
  for (const name of ["tell", "optchat.tell", "mcp__optchat__tell"])
    expect(agentMessage(call(name, { id: "a1", message }))).toEqual({ channel: "agent", to: "a1", text: message });
  expect(agentMessage(call("optchat", { server: "optchat", tool: "tell", arguments: { id: "a1", message } }))).toEqual({
    channel: "agent",
    to: "a1",
    text: message,
  });
  expect(agentMessage(call("mcp__other__tell", { id: "a1", message }))).toBeUndefined();
  expect(agentMessage(call("tell", { message }))).toBeUndefined();
});

// Leo, 2026-11-22, after a reload: "Sent to a6c31b7e". The page held no row of that helper's Agent
// call, so nothing on it named the id. The daemon names it on the SendMessage itself
// (`_meta.acpmux.recipient`, acpmux subagents.rs), and both the v1 record and the v2 tool row
// carry that name to the row.
test("a SendMessage names the subagent the daemon named, with no Agent call on the page", async () => {
  const { mergeToolItem, withRecipient } = await import("../direct/toolItems");
  const { adaptRow } = await import("../rows/adapter");
  const { recipientName, shortId } = await import("./agentNames");
  const update = {
    sessionUpdate: "tool_call",
    toolCallId: "toolu_send",
    title: "SendMessage",
    kind: "other",
    status: "pending",
    _meta: { claude: { tool: "SendMessage" } },
    rawInput: { to: "a6c31b7ee45d67550", message: "Your cmux-ci run for lane--beyer-worked is queued." },
  };
  const params = { sessionId: "s1", _meta: { acpmux: { recipient: "Watch the cmux-ci run" } }, update };
  const names = new Map<string, string>();
  const reads = (tool: Parameters<typeof agentMessage>[0]) => {
    const message = agentMessage(tool)!;
    return recipientName(message.to!, names) ?? message.toName ?? shortId(message.to!);
  };
  // v1: the name is on the record's params, not on the update; a later update naming nothing keeps it.
  const v1 = mergeToolItem(undefined, withRecipient(update, params), "toolu_send", "", 1);
  const done = mergeToolItem(v1, { toolCallId: "toolu_send", status: "completed" }, "toolu_send", "", 2);
  expect(reads(done.tool!)).toBe("Watch the cmux-ci run");
  // Without the daemon's name, the row reads the bare id: the line Leo saw.
  expect(reads(mergeToolItem(undefined, update, "toolu_send", "", 1).tool!)).toBe("a6c31b7e");
  // A name the page has (an Agent call in its window) still comes first.
  names.set("a6c31b7ee45d67550", "Watch the run (page)");
  expect(reads(done.tool!)).toBe("Watch the run (page)");
  names.clear();
  // v2: the tool row's `recipient` field.
  const [v2] = adaptRow(
    {
      row: {
        id: 7,
        rev: 1,
        kind: "tool",
        at: 1794480726,
        open: false,
        est: 1,
        body: { ...update, callId: "toolu_send", recipient: "Watch the cmux-ci run" },
      },
    } as any,
    new Map(),
    {} as any,
  );
  expect(reads(v2!.items![0]!.tool!)).toBe("Watch the cmux-ci run");
});

test("Antigravity send_message with Recipient/Message and daemon recipient name renders as an agent message", async () => {
  const { mergeToolItem, withRecipient } = await import("../direct/toolItems");
  const update = {
    sessionUpdate: "tool_call",
    toolCallId: "agy-send-1",
    name: "send_message",
    title: "send_message",
    status: "in_progress",
    rawInput: {
      Recipient: "child-conv-abc123",
      Message: "Check the workflow card elapsed timer",
    },
  };
  const params = { _meta: { acpmux: { recipient: "UI Auditor" } } };
  const item = mergeToolItem(undefined, withRecipient(update, params), "agy-send-1", "", 1);
  expect(agentMessage(item.tool!)).toEqual({
    channel: "agent",
    to: "child-conv-abc123",
    toName: "UI Auditor",
    text: "Check the workflow card elapsed timer",
  });
  const gmail = mergeToolItem(
    undefined,
    {
      sessionUpdate: "tool_call",
      toolCallId: "mcp-gmail-1",
      title: "mcp__gmail__send_message",
      status: "completed",
      rawInput: { Recipient: "alice@example.com", Message: "Hi" },
    },
    "mcp-gmail-1",
    "",
    2,
  );
  expect(agentMessage(gmail.tool!)).toBeUndefined();

  // Live Antigravity ACP emits `title: "Run send_message"` with `name: "send_message"` and args/rawInput.
  const liveRun = mergeToolItem(
    undefined,
    withRecipient(
      {
        sessionUpdate: "tool_call",
        toolCallId: "agy-send-live",
        name: "send_message",
        title: "Run send_message",
        kind: "other",
        status: "completed",
        args: {
          Recipient: "f8219bfa-f2ca-4086-905d-beb38536b04a",
          Message: "Pick Variant A with the gear glyph.",
        },
        rawInput: {
          Recipient: "f8219bfa-f2ca-4086-905d-beb38536b04a",
          Message: "Pick Variant A with the gear glyph.",
        },
      },
      { _meta: { acpmux: { recipient: "Badge Designer" } } },
    ),
    "agy-send-live",
    "",
    3,
  );
  expect(agentMessage(liveRun.tool!)).toEqual({
    channel: "agent",
    to: "f8219bfa-f2ca-4086-905d-beb38536b04a",
    toName: "Badge Designer",
    text: "Pick Variant A with the gear glyph.",
  });

  // Args-only Antigravity update (without rawInput) still populates inputSummary and parses cleanly.
  const argsOnly = mergeToolItem(
    undefined,
    {
      sessionUpdate: "tool_call",
      toolCallId: "agy-send-args",
      name: "send_message",
      title: "Run send_message",
      kind: "other",
      status: "in_progress",
      args: {
        Recipient: "4c4a2a74-bab2-4489-b56f-a72b9e2e6f58",
        Message: "Check the failing preflight.",
      },
    },
    "agy-send-args",
    "",
    4,
  );
  expect(agentMessage(argsOnly.tool!)).toEqual({
    channel: "agent",
    to: "4c4a2a74-bab2-4489-b56f-a72b9e2e6f58",
    text: "Check the failing preflight.",
  });

  // A "Run " prefix on an MCP tool of a similar name must still not match.
  const runGmail = mergeToolItem(
    undefined,
    {
      sessionUpdate: "tool_call",
      toolCallId: "mcp-gmail-2",
      title: "Run mcp__gmail__send_message",
      status: "completed",
      rawInput: { Recipient: "alice@example.com", Message: "Hi" },
    },
    "mcp-gmail-2",
    "",
    5,
  );
  expect(agentMessage(runGmail.tool!)).toBeUndefined();
});

test("Antigravity send_message retroactively unescapes truncated JSON-quoted Message bodies", () => {
  const msg = agentMessage({
    id: "ag-trunc-1",
    title: "Run send_message",
    status: "completed",
    inputSummary: JSON.stringify({
      Recipient: "parent-1",
      Message: '"Wave 49A\\n\\n### PR & Branch\\n- \\\"ready\\\"\n<truncated 603 bytes>',
    }),
  });
  expect(msg).toEqual({
    channel: "agent",
    to: "parent-1",
    text: 'Wave 49A\n\n### PR & Branch\n- "ready"\n\n<truncated 603 bytes>',
  });
});
