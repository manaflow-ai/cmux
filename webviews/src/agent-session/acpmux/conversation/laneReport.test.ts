import { expect, test } from "bun:test";
import { laneNotice } from "../../../chat/transcript/conversation/laneReport";

test("inbox notice strips the harness wrapper and keeps each delivery preview", () => {
  const text = [
    "New messages from other agents in 2 threads. They need no turn of your own: read a thread whole with the inbox_read tool.",
    "- 1 new in #29626 from stranded-composer-land: merged #29626 (thread from:strand/pr:29626)",
    '- 2 new in "coord" from origin-assist, pane-tools (thread topic:coord):',
    "> origin-assist: ready for review",
    "> pane-tools: checks are green",
  ].join("\n");
  const parsed = laneNotice({ name: "inbox", text, raw: `[inbox] ${text}` });
  expect(parsed).toMatchObject({ kind: "inbox", preview: "stranded-composer-land, pane-tools" });
  if (parsed?.kind !== "inbox") return;
  expect(parsed.threads).toEqual([
    {
      id: "from:strand/pr:29626",
      sender: "stranded-composer-land",
      preview: "merged #29626",
      messages: [{ sender: "stranded-composer-land", text: "merged #29626" }],
    },
    {
      id: "topic:coord",
      sender: "pane-tools",
      preview: "checks are green",
      messages: [
        { sender: "origin-assist", text: "ready for review" },
        { sender: "pane-tools", text: "checks are green" },
      ],
    },
  ]);
  // Keep the raw body for the disclosure panel; the renderer strips wrapper text when it
  // expands the notice into message rows.
  expect(parsed.body).toContain("inbox_read");
});

// Review of #37653: an older acpmux's suffix, "(self-declared, unauthenticated)", holds a comma, so
// a line's senders are read whole before they are split.
test("an older inbox line's unverified suffix is read before its senders are split", () => {
  const notice = (from: string) => {
    const text = `New messages from other agents in 1 thread.\n- 1 new in #5 from ${from}: hi (thread pr:5)`;
    const parsed = laneNotice({ name: "inbox", text, raw: `[inbox] ${text}` });
    return parsed?.kind === "inbox" ? parsed.threads?.[0] : undefined;
  };
  const last = notice("lane-b, lane-a (self-declared, unauthenticated)");
  expect(last).toMatchObject({ sender: "lane-a", unverified: true });
  expect(last?.messages).toEqual([{ sender: "lane-a", text: "hi", unverified: true }]);
  const first = notice("lane-a (self-declared, unauthenticated), lane-b");
  expect(first?.sender).toBe("lane-b");
  expect(first?.unverified).toBeUndefined();
});

// A thread acpmux named (`noticeThreads`) keeps its sender: the text's line repeats it for older
// clients, and a name read back from that line never replaces it.
test("a structured notice thread keeps its sender over the text's", () => {
  const text = "New messages from other agents in 1 thread.\n- 1 new in #5 from lane-a: hi (thread pr:5)";
  const parsed = laneNotice({
    name: "inbox",
    text,
    raw: `[inbox] ${text}`,
    noticeThreads: [{ id: "pr:5", sender: "vm-1/lane-a" }],
  });
  if (parsed?.kind !== "inbox") throw new Error("not an inbox notice");
  expect(parsed.threads?.[0]?.sender).toBe("vm-1/lane-a");
  expect(parsed.preview).toBe("vm-1/lane-a");
});

// Leo, on a lane report's opened card: "idk what this output is supposed to be trying to do". It said
// its headline three times (the line, the header again with "· turn 2, idle", the excerpt) and
// showed its details as raw JSON, `{"commits": [], "session": "01a2…"}`.
test("an opened lane report says each fact once and holds no raw JSON", () => {
  const text =
    "I'll wait for both background tasks. · turn 2, idle\nI'll wait for both background tasks.\nPull requests: cmux#66366";
  const parsed = laneNotice({
    name: "acpmux-drift-gate",
    text,
    raw: `[acpmux-drift-gate] ${text}`,
    report: true,
    sessionId: "01a2294e-e8dd",
    details: { commits: [], session: "01a2294e-e8dd" },
  });
  expect(parsed).toMatchObject({ kind: "report", preview: "I'll wait for both background tasks." });
  expect(parsed?.body).toBe("Pull requests: cmux#66366");
  // Empty commits are no fact and the session is the line's chip: no Details at all.
  expect(parsed?.details).toBeUndefined();
});

test("a lane report's excerpt that says more than its headline stays, and a state that is news shows", () => {
  const text =
    "Fixed the crash. · turn 4, blocked: needs the signing key\nFixed the crash. The retry now waits for the socket.";
  const parsed = laneNotice({ name: "lane", text, raw: text, report: true, sessionId: "lane-1" });
  expect(parsed?.preview).toBe("Fixed the crash.");
  expect(parsed?.body).toBe("Blocked: needs the signing key.\nFixed the crash. The retry now waits for the socket.");
});

test("a lane report's details read as plain lines: commits kept, empty fields and the chip's session out", () => {
  const text = "SHIP at abcdef123456 · no findings · turn 2, idle";
  const details = { session: "lane-7", commits: ["abcdef1234567890", "fedcba6543210000"], note: "" };
  const parsed = laneNotice({ name: "builder", text, raw: text, report: true, sessionId: "lane-7", details });
  // A headline alone is the card's words once.
  expect(parsed?.body).toBe("SHIP at abcdef123456 · no findings");
  expect(parsed?.details).toBe("Commits: abcdef1234567890 fedcba6543210000");
  // With no chip on the line, the session is a fact the card does not show.
  const unbound = laneNotice({ name: "builder", text, raw: text, report: true, details: { session: "lane-7" } });
  expect(unbound?.details).toBe("Session: lane-7");
});
