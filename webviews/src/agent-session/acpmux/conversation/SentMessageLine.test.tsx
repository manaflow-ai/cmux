// l10n-allow-file: test fixtures.
// The sent-message row (SentMessageLine.tsx) a shell `acpmux send` draws: its sentence, the
// message's first line, and what opens under it.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxActivity } from "../../../chat/transcript/model";
import { acpmuxSendCall } from "../../../chat/transcript/conversation/acpmuxSends";
import { sendEntries, toolGroups, type SentEntry } from "../../../chat/transcript/conversation/toolGroups";
import { AcpmuxSendLine } from "../../../chat/transcript/conversation/SentMessageLine";
import { sentPageMatches } from "../../../chat/transcript/conversation/sentPageMatches";
import { ToolRows } from "../../../chat/transcript/conversation/TurnRows";
import { configureSentLook } from "../../../chat/transcript/conversation/sentMessageLineModel";
import { configureMessageLineLook } from "../../../chat/transcript/conversation/messageLineLook";
import { resetTranscriptDisclosure } from "../../../chat/transcript/conversation/transcriptDisclosureModel";
import { SubsessionContext, SubsessionStore } from "../../../chat/transcript/subagents/subsessions";
import type { AcpmuxSessionEntry } from "../../../chat/transcript/sessionList";
import { settleReact } from "../../../../test/support/domTeardown";
import { shownText } from "../../../../test/support/factsCard";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  resetTranscriptDisclosure();
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function render(node: ReactNode): Promise<HTMLElement> {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
}

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const bash = (command: string, fields: Partial<Tool> = {}): Tool => ({
  id: `toolu_${command.length}`,
  title: command.slice(0, 120),
  kind: "execute",
  status: "completed",
  command,
  description: "Report merge to coord-deputy",
  ...fields,
});

async function line(tool: Tool, store?: SubsessionStore, opened: string[] = []): Promise<HTMLElement> {
  const send = acpmuxSendCall(tool);
  if (!send) throw new Error(`not a send: ${tool.command}`);
  const row = <AcpmuxSendLine tool={tool} send={send} />;
  if (!store) return render(row);
  const chats = { store, open: (id: string) => void opened.push(id) };
  return render(<SubsessionContext.Provider value={chats}>{row}</SubsessionContext.Provider>);
}

const listed = (...entries: Partial<AcpmuxSessionEntry>[]) => {
  const store = new SubsessionStore();
  store.set(entries.map((entry, at) => ({ sessionId: `s${at}`, ...entry }) as AcpmuxSessionEntry));
  return store;
};

/// A sent row's parts: its root (`data-send-state`), the line's words as read (the sender's
/// sentence, the first line, the status), its toggle, and a click on the line. The row is the one
/// message row (AgentMessageRow.tsx): its toggle, in the sentence, says whether it is open.
const rowOf = (container: ParentNode, at = 0) => [...container.querySelectorAll<HTMLElement>(".cv-sent-msg")][at]!;
const lineText = (row: HTMLElement) =>
  [...row.querySelector(":scope > .cv-agentmsg__line")!.children]
    .map((part) => shownText(part).trim())
    .filter(Boolean)
    .join(" ");
const toggleOf = (row: HTMLElement) =>
  row.querySelector<HTMLButtonElement>(":scope > .cv-agentmsg__line .cv-agentmsg__toggle")!;
const expanded = (row: HTMLElement) => toggleOf(row).getAttribute("aria-expanded");
const rawButton = (container: ParentNode) =>
  container.querySelector<HTMLButtonElement>(".cv-sent__raw > .cv-received__more");

test("a sent message uses its call date for inline timestamp hover", async () => {
  const container = await line(
    bash("acpmux send --no-wait coord-deputy 'Finished at 10:20 UTC.'", {
      startedAt: Date.UTC(2026, 10, 19, 10, 30),
      output: "queued",
    }),
  );
  await act(async () => toggleOf(rowOf(container)).click());
  expect(container.querySelector(".cv-received__text time.cv-time-hover")?.getAttribute("datetime")).toBe(
    "2026-11-19T10:20:00.000Z",
  );
});

test("a historical sent message falls back to its stored row date", async () => {
  const tool = bash("acpmux send --no-wait coord-deputy 'Finished at 10:20 UTC.'", { output: "queued" });
  const container = await render(
    <ToolRows
      row={{
        id: "historical-send",
        kind: "activity",
        version: 1,
        at: Date.UTC(2026, 10, 19, 10, 30),
        settled: true,
        items: [{ kind: "tool", text: tool.title, tool }],
      }}
    />,
  );
  await act(async () => toggleOf(rowOf(container)).click());
  expect(container.querySelector(".cv-received__text time.cv-time-hover")?.getAttribute("datetime")).toBe(
    "2026-11-19T10:20:00.000Z",
  );
});

test("a sent message reads its target, how it was taken and its first line, and opens to all of it", async () => {
  const container = await line(
    bash("acpmux send --no-wait coord-deputy - <<'EOF'\n## Merged #4182\n\nThe review passed.\nEOF", {
      output: "queued",
    }),
  );
  const row = rowOf(container);
  expect(lineText(row)).toBe("Sent to coord-deputy Merged #4182 Queued");
  expect(row.dataset.sendState).toBe("sent");
  expect(row.classList.contains("is-live")).toBe(false);
  expect(expanded(row)).toBe("false");
  await act(async () => toggleOf(row).click());
  expect(expanded(row)).toBe("true");
  expect(container.querySelector(".cv-received__text h2")?.textContent).toBe("Merged #4182");
  // Open, the message shows once: under the row, not again as the row's first line.
  expect(lineText(row)).toBe("Sent to coord-deputy Queued");
  expect(row.querySelector(".cv-sent__preview")).toBeNull();
  // The command stays one more click away, behind Raw, as its plain command row.
  expect(container.querySelector("[data-tool-id]")).toBeNull();
  await act(async () => rawButton(container)!.click());
  expect(container.querySelector(".cv-sent__raw [data-tool-id]")?.textContent).toContain(
    "acpmux send --no-wait coord-deputy",
  );
  expect(container.querySelector(".cv-shell")).toBeNull();
});

test("a direct recorded heredoc send stays compact and opens to rendered Markdown", async () => {
  const container = await line(
    bash("acpmux send --no-wait coord-deputy - <<'EOF'\n## Ready\n\n- checks pass\nEOF", { output: "queued" }),
  );
  const row = rowOf(container);
  expect(lineText(row)).toContain("Sent to coord-deputy");
  expect(lineText(row)).not.toContain("cat > /tmp/review.md");
  await act(async () => toggleOf(row).click());
  expect(container.querySelector(".cv-received__text h2")?.textContent).toBe("Ready");
  expect(container.querySelectorAll(".cv-received__text li").length).toBe(1);
  expect(container.querySelector(".cv-received__text")?.textContent).toContain("checks pass");
});

test("closing the row brings its first line back", async () => {
  const container = await line(bash("acpmux send --no-wait coord-deputy 'Restore base.'", { output: "queued" }));
  const row = rowOf(container);
  await act(async () => toggleOf(row).click());
  expect(lineText(row)).toBe("Sent to coord-deputy Queued");
  await act(async () => toggleOf(row).click());
  expect(lineText(row)).toBe("Sent to coord-deputy Restore base. Queued");
});

test("the quote look drops its quoted line while the row is open", async () => {
  configureSentLook("quote");
  try {
    const container = await line(bash("acpmux send --no-wait coord-deputy 'Restore base.'", { output: "queued" }));
    const row = rowOf(container);
    expect(lineText(row)).toContain("“Restore base.”");
    await act(async () => toggleOf(row).click());
    expect(lineText(row)).not.toContain("Restore base.");
  } finally {
    await act(async () => configureSentLook("sentence"));
  }
});

test("in flight it is live, with the spinner", async () => {
  const running = await line(bash("acpmux send lane 'status?'", { status: "in_progress" }));
  const row = rowOf(running);
  expect(lineText(row)).toBe("Sending to lane status?");
  expect(row.classList.contains("is-live")).toBe(true);
  expect(row.querySelector(".cv-received__mark svg")).not.toBeNull();
});

test("a send whose text comes from a file names its target and the file", async () => {
  const unknown = await line(bash(`acpmux send reports:leo "$(cat /tmp/summary.md)"`, { output: "" }));
  expect(lineText(rowOf(unknown))).toBe("Sent to reports:leo /tmp/summary.md");
  expect(unknown.querySelector(".cv-sent__file")?.textContent).toBe("/tmp/summary.md");
});

test("a failed send says it could not send and opens to its output", async () => {
  const container = await line(
    bash("acpmux send perf-lane 'Profile it.'", {
      status: "failed",
      output: 'Exit code 4\nacpmux: no_session: no session matches "perf-lane"',
    }),
  );
  const row = rowOf(container);
  expect(lineText(row)).toBe("Couldn't send to perf-lane");
  expect(row.dataset.sendState).toBe("failed");
  await act(async () => toggleOf(row).click());
  // Raw starts open on a failed send, its plain command row naming why.
  expect(rawButton(container)!.getAttribute("aria-expanded")).toBe("true");
  expect(container.querySelector(".cv-sent__raw")?.textContent).toContain("no_session");
});

test("toolGroups draws a send as its own entry, between the commands around it", () => {
  const item = (tool: Tool): AcpmuxActivity => ({ kind: "tool", text: tool.title, tool });
  const groups = toolGroups([
    item(bash("git status", { id: "a" })),
    item(bash("acpmux send lane 'status?'", { id: "b" })),
    item(bash("git log -1", { id: "c" })),
  ]);
  expect(groups.map((group) => group.type)).toEqual(["item", "send", "item"]);
});

test("a compound command's send says the other work, which stays behind Raw", async () => {
  const container = await line(
    bash("cd ~/wt && git fetch -q && acpmux send --no-wait --from me coord-deputy 'Restore base.'; reach box 'df -h'", {
      output: "queued",
    }),
  );
  const row = rowOf(container);
  expect(lineText(row)).toBe("Sent to coord-deputy · and 2 more commands Restore base. Queued");
  await act(async () => toggleOf(row).click());
  await act(async () => rawButton(container)!.click());
  // The plain command row opens to the whole command.
  await act(async () => container.querySelector<HTMLElement>(".cv-sent__raw [data-tool-id]")!.click());
  expect(container.querySelector(".cv-sent__raw")?.textContent).toContain("git fetch -q");
});

const chats = () => listed({ name: "coord-deputy" }, { name: "studio-mac/scroll-jitter", peer: "studio-mac" });

test("the target opens its chat when the session list has it, without opening the row", async () => {
  const opened: string[] = [];
  const container = await line(bash("acpmux send coord-deputy 'hi'"), chats(), opened);
  const link = container.querySelector<HTMLButtonElement>(".cv-sent__target")!;
  expect(link.textContent).toBe("coord-deputy");
  await act(async () => link.click());
  expect(opened).toEqual(["s0"]);
  expect(expanded(rowOf(container))).toBe("false");
});

test("a host:name target finds the peer's chat listed as host/name", async () => {
  const opened: string[] = [];
  const container = await line(bash("acpmux send studio-mac:scroll-jitter 'hi'"), chats(), opened);
  await act(async () => container.querySelector<HTMLButtonElement>(".cv-sent__target")!.click());
  expect(opened).toEqual(["s1"]);
});

test("a target the session list does not have is plain text", async () => {
  const container = await line(bash("acpmux send reports:leo 'hi'"), chats());
  expect(container.querySelector(".cv-sent__target")).toBeNull();
  expect(lineText(rowOf(container))).toContain("Sent to reports:leo");
});

test("a target that is a listed chat's id opens that chat", async () => {
  const opened: string[] = [];
  const container = await line(bash("acpmux send s0 'hi'"), chats(), opened);
  await act(async () => container.querySelector<HTMLButtonElement>(".cv-sent__target")!.click());
  expect(opened).toEqual(["s0"]);
});

test("a send that fails while open shows its Raw", async () => {
  const command = "acpmux send perf-lane 'Profile it.'";
  const container = await line(bash(command, { status: "in_progress" }));
  await act(async () => toggleOf(rowOf(container)).click());
  expect(container.querySelector("[data-tool-id]")).toBeNull();
  const failed = bash(command, { status: "failed", output: "Exit code 4\nacpmux: no_session" });
  await act(async () => root!.render(<AcpmuxSendLine tool={failed} send={acpmuxSendCall(failed)!} />));
  expect(lineText(rowOf(container))).toBe("Couldn't send to perf-lane");
  expect(rawButton(container)!.getAttribute("aria-expanded")).toBe("true");
  expect(container.querySelector(".cv-sent__raw")?.textContent).toContain("no_session");
});

test("a send the call does not say went reads only who it was for", async () => {
  const container = await line(
    bash("git push -q && acpmux send --no-wait lane 'Pushed.'; git status --short", { exitCode: 0, output: "" }),
  );
  const row = rowOf(container);
  expect(row.dataset.sendState).toBe("ended");
  expect(lineText(row)).toBe("Message to lane · and 2 more commands Pushed.");
});

test("a batch's message names its recipient and the file its words came from; opening one shows the whole shell body at once", async () => {
  const command =
    'cd /tmp/coord; s(){ acpmux send --no-wait --from coord "$1" "$(cat "$2")" 2>&1 | tail -1; }; s nightly escalate.md; s owner relay.md';
  const tool = bash(command, { output: "queued\nqueued" });
  const groups = toolGroups([{ kind: "tool", text: tool.title, tool }]);
  const sends = sendEntries(groups).map((group) => group.send);
  const container = await render(
    <>
      {sends.map((send) => (
        <AcpmuxSendLine key={send.index} tool={tool} send={send} />
      ))}
    </>,
  );
  const rows = [...container.querySelectorAll<HTMLElement>(".cv-sent-msg")];
  expect(rows.map(lineText)).toEqual(["Sent to nightly escalate.md Queued", "Sent to owner relay.md Queued"]);
  expect(rows[0]!.querySelector(".cv-sent__file")?.textContent).toBe("escalate.md");
  // Each message opens on its own.
  await act(async () => toggleOf(rows[1]!).click());
  expect(expanded(rows[0]!)).toBe("false");
  expect(expanded(rows[1]!)).toBe("true");
  // Its words are not in the transcript: it opens straight to the call, with no Raw to click
  // (Leo 2026-10-26: "I EXPAND THEN ALL I SEE IS ... RAW").
  expect(rawButton(container)).toBeNull();
  expect(container.querySelector(".cv-sent__call [data-tool-id]")?.textContent).toContain("s(){ acpmux send --no-wait");
  // The call is a row, so it opens bare at the child step, never a row inside the message card
  // (design/chat-row-anatomy.md; frame 03 of Leo's 2026-11-21 05:30Z video).
  expect(container.querySelector(".cv-agentmsg__card .cv-sent__call")).toBeNull();
  expect(container.querySelector(".cv-agentmsg__bare > .cv-sent__call")).not.toBeNull();
});

test("a send of a file the agent wrote with Write opens to that message rendered, its command behind Raw", async () => {
  // Leo's row (2026-10-26): the message written by Write, then sent from the file through bash -c.
  const write: Tool = {
    id: "write",
    kind: "edit",
    status: "completed",
    title: "Write /tmp/coord/m1276.txt",
    diffs: [{ path: "/tmp/coord/m1276.txt", newText: "## Composer\n\n- **ship** it\n" }],
    startedAt: 1,
    endedAt: 2,
  };
  const tool = bash(
    `bash -c '"/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux" send --no-wait --from coord build-box/composer - < /tmp/coord/m1276.txt 2>&1 | tail -1'`,
    { output: "queued for delivery 01a17aa5", startedAt: 3, endedAt: 4 },
  );
  const groups = toolGroups([write, tool].map((call) => ({ kind: "tool" as const, text: call.title, tool: call })));
  const send = groups.flatMap((group) => (group.type === "send" ? [group.send] : []))[0]!;
  const container = await render(<AcpmuxSendLine tool={tool} send={send} />);
  const row = rowOf(container);
  expect(lineText(row)).toContain("Composer");
  await act(async () => toggleOf(row).click());
  expect(container.querySelector(".cv-received__text h2")?.textContent).toBe("Composer");
  expect(container.querySelector(".cv-received__text strong")?.textContent).toBe("ship");
  // The command waits behind Raw.
  expect(container.querySelector("[data-tool-id], .cv-shell")).toBeNull();
  expect(rawButton(container)).not.toBeNull();
});

test("the default keeps the chip, the count and the first line on one line; stacked is a gallery look", async () => {
  // Leo, 2026-11-03, on the stacked rows (#33249): "i don't think these subtitles are as good as just
  // doing it directly in the same line".
  const tell = bash("acpmux send --no-wait coord-deputy 'Restore base, then report.'", { output: "queued" });
  const inline = await line(tell);
  const row = rowOf(inline);
  expect(lineText(row)).toBe("Sent to coord-deputy Restore base, then report. Queued");
  expect(inline.querySelector(".cv-agentmsg__below")).toBeNull();
  configureMessageLineLook("stacked");
  try {
    const stacked = await line(tell);
    expect(lineText(rowOf(stacked))).toBe("Sent to coord-deputy Queued");
    expect(stacked.querySelector(".cv-agentmsg__below")?.textContent).toBe("Restore base, then report.");
  } finally {
    await act(async () => configureMessageLineLook("single"));
  }
});

test("Find in a paged tag send mounts one row for the text every recipient shares, and a recipient's own row for its name", () => {
  const item = { id: "tag-send", tool: bash("acpmux send --tag crew -") } as unknown as AcpmuxActivity;
  const sent = (target: string, text: string) =>
    ({ type: "send", item, send: { target, text, state: "sent" } }) as unknown as SentEntry;
  const tag = Array.from({ length: 1025 }, (_, at) => sent(`peer-${at}`, "hello crew"));
  expect(sentPageMatches(tag, { needle: "hello" })).toEqual([0]);
  expect(sentPageMatches(tag, { needle: "peer-1024" })).toEqual([1024]);
  // A batch whose messages say different things still finds each one.
  const batch = [sent("a", "hello one"), sent("b", "hello two"), sent("c", "bye")];
  expect(sentPageMatches(batch, { needle: "hello" })).toEqual([0, 1]);
});
