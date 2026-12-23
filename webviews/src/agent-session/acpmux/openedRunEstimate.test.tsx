// l10n-allow-file: test fixture commands and paths, not shipped UI.
// A folded run's line or group the reader opened is estimated open (model.ts `foldedRunSteps`), at the
// height the transcript draws it: its line, the 4px gap the fold holds, and its steps, kept to the
// 224px scroll box of the default arm (RunScroll.tsx). The estimate places the row whenever its drawn
// height is gone (another width, its "Worked for" or message run closed and opened again, history
// paged out and back). Before, it was the closed line (22px) whatever the reader opened: the rows
// under an opened "Read 2 files and ran a command" (drawn 92px) were placed 70px too high and moved
// down when it mounted, and an opened run of 30 commands (drawn 250px) 228px too high (Leo,
// 2026-11-17: "the shifts every time I'm scrolling"). The heights expected are the ones Chrome drew
// for these runs at 1100x800 (bench gap probe, gallery entries).
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { layoutConversation, type AcpmuxActivity, type AcpmuxRow } from "./model";
import { TRANSCRIPT_LINE_ROW as LINE } from "./transcriptGrid";
import { TranscriptDisclosureProvider } from "./conversation/transcriptDisclosure";
import {
  resetTranscriptDisclosure,
  sendDisclosureKey,
  useTranscriptDisclosure,
  type DisclosureSetter,
} from "./conversation/transcriptDisclosureModel";
import { groupDisclosureKey, runDisclosureKey, sendGroupDisclosureKey } from "./conversation/turnRowsModel";
import {
  resetSentPageState,
  SEND_PAGE_SIZE,
  sentPageBounds,
  sentPageStateSignature,
  sentPageView,
  sendKey,
  setSentPage,
  setSentPageFind,
} from "./conversation/sentMessageLineModel";
import { runStretches, toolGroups } from "./conversation/toolGroups";
import { settleReact } from "../../../test/support/domTeardown";
import { setExperimentSwitches } from "../../experiments/switches";
import { resetChatDetails, setChatDetail } from "./conversation/chatDetailChoice";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  setExperimentSwitches({});
  if (root) await act(async () => root!.unmount());
  resetChatDetails();
  resetTranscriptDisclosure();
  resetSentPageState();
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

/// The reader's click on line `key`, through the store ToolRows reads (`useTranscriptDisclosure`).
async function setLine(sessionId: string, key: string, open: boolean) {
  dom ??= new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  for (const name of ["window", "document", "navigator", "IS_REACT_ACT_ENVIRONMENT"])
    if (!saved.has(name)) saved.set(name, scope[name]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  let set: DisclosureSetter | undefined;
  function Line() {
    [, set] = useTranscriptDisclosure(key);
    return null;
  }
  await act(async () => {
    root ??= createRoot(dom!.window.document.getElementById("root")!);
    root.render(
      <TranscriptDisclosureProvider sessionId={sessionId}>
        <Line />
      </TranscriptDisclosureProvider>,
    );
  });
  await act(async () => set!(open));
}

const command = (id: string, line: string): AcpmuxActivity => ({
  kind: "tool",
  text: line,
  tool: { id, title: line, kind: "execute", status: "completed", command: line, output: "ok\n", exitCode: 0 },
});
const send = (id: string, target: string, text: string): AcpmuxActivity => ({
  kind: "tool",
  text: `acpmux send --no-wait ${target} '${text}'`,
  tool: {
    id,
    title: "Bash",
    kind: "execute",
    status: "completed",
    command: `acpmux send --no-wait ${target} '${text}'`,
    output: "queued\n",
    exitCode: 0,
  },
});
const subsessionSend = (id: string, text: string): AcpmuxActivity => ({
  kind: "tool",
  text: "mcp__cmux-subsessions__send_message",
  tool: {
    id,
    title: "mcp__cmux-subsessions__send_message",
    kind: "other",
    status: "completed",
    inputSummary: JSON.stringify({ sessionId: "child-1", text }),
    output: JSON.stringify({ delivery: "queued" }),
  },
});
const read = (id: string, path: string): AcpmuxActivity => ({
  kind: "tool",
  text: `Read ${path}`,
  tool: { id, title: `Read ${path}`, kind: "read", status: "completed", locations: [{ path }] },
});
/// A finished run in an opened "Worked for", as turns.ts shapes it: folded, its line closed.
const run = (id: string, items: AcpmuxActivity[]): AcpmuxRow =>
  ({ id, version: 1, at: 0, kind: "activity", settled: true, foldRun: true, items }) as AcpmuxRow;
const estimate = (row: AcpmuxRow, sessionId: string) =>
  layoutConversation([row], 800, undefined, undefined, undefined, undefined, sessionId).heights[0];
/// The chat menu's level pick, as a reader makes it (the mounted lines hear it).
const setLevel = async (sessionId: string, level: "normal" | "thinking" | "verbose") =>
  act(async () => setChatDetail(sessionId, level));
const keyOf = (row: AcpmuxRow) => {
  const stretch = runStretches(row, toolGroups(row.items!))[0]!;
  if (stretch.fold) return runDisclosureKey(stretch, row.id);
  const group = stretch.groups[0]!;
  return group.type === "sendGroup" ? sendGroupDisclosureKey(group) : groupDisclosureKey(group, 0, row.id)!;
};

test("an opened send group is estimated at its header plus its child message rows", async () => {
  const row = run("sends", [send("send-1", "lane-a", "First message"), send("send-2", "lane-b", "Second message")]);
  const sessionId = "opened-sends";
  const key = keyOf(row);
  expect(estimate(row, sessionId)).toBe(LINE);
  await setLine(sessionId, key, true);
  expect(estimate(row, sessionId)).toBe(3 * LINE);
});

test("an opened paged send group estimates the mounted first page and pager", async () => {
  const row = run(
    "paged-sends",
    Array.from({ length: SEND_PAGE_SIZE + 1 }, (_, at) => send(`send-${at}`, `lane-${at}`, `Message ${at}`)),
  );
  const sessionId = "paged-sends-chat";
  await setLine(sessionId, keyOf(row), true);
  expect(estimate(row, sessionId)).toBe((SEND_PAGE_SIZE + 2) * LINE);
  expect(sentPageBounds(SEND_PAGE_SIZE + 1, 0)).toEqual({ current: 0, lastPage: 1, start: 0, end: SEND_PAGE_SIZE });
});

test("send-page bounds cover empty, full, first-overflow, and two-full-page groups", () => {
  expect(sentPageBounds(0, 0)).toEqual({ current: 0, lastPage: 0, start: 0, end: 0 });
  expect(sentPageBounds(SEND_PAGE_SIZE, 0)).toEqual({ current: 0, lastPage: 0, start: 0, end: SEND_PAGE_SIZE });
  expect(sentPageBounds(SEND_PAGE_SIZE + 1, 0)).toEqual({ current: 0, lastPage: 1, start: 0, end: SEND_PAGE_SIZE });
  expect(sentPageBounds(SEND_PAGE_SIZE * 2, 1)).toEqual({
    current: 1,
    lastPage: 1,
    start: SEND_PAGE_SIZE,
    end: SEND_PAGE_SIZE * 2,
  });
});

test("an opened send group estimates the selected next page, including a taller opened message", async () => {
  const row = run(
    "selected-page",
    Array.from({ length: SEND_PAGE_SIZE + 1 }, (_, at) =>
      send(`send-${at}`, `lane-${at}`, at === SEND_PAGE_SIZE ? "A long message. ".repeat(80) : `Message ${at}`),
    ),
  );
  const sessionId = "selected-page-chat";
  const key = keyOf(row);
  await setLine(sessionId, key, true);
  const firstPage = estimate(row, sessionId);
  setSentPage(sessionId, key, row.id, 1);
  const nextPage = estimate(row, sessionId);
  await setLine(sessionId, sendDisclosureKey(sendKey(`send-${SEND_PAGE_SIZE}`)), true);
  const nextPageWithOpenMessage = estimate(row, sessionId);
  expect(nextPage).not.toBe(firstPage);
  expect(nextPageWithOpenMessage).toBeGreaterThan(nextPage);
});

test("Find mounts a sparse match on a later send row instead of the current page", () => {
  const row = run(
    "sparse-find",
    Array.from({ length: SEND_PAGE_SIZE * 2 }, (_, at) =>
      send(`send-${at}`, at === 47 ? "needle-lane" : `lane-${at}`, `Message ${at}`),
    ),
  );
  const group = toolGroups(row.items!)[0]!;
  expect(group.type).toBe("sendGroup");
  if (group.type !== "sendGroup") return;
  const key = sendGroupDisclosureKey(group);
  setSentPageFind("sparse-find-chat", key, row.id, { needle: "needle" });
  const view = sentPageView("sparse-find-chat", key, group.entries);
  expect(view.matches).toEqual([47]);
  expect(view.mounted).toEqual([47]);
  expect(view.pager).toBe(false);
});

test("changing the Find target changes the remembered send-page state", () => {
  const row = run(
    "find-target-change",
    Array.from({ length: SEND_PAGE_SIZE * 2 }, (_, at) =>
      send(`send-${at}`, at === 40 ? "needle-a" : at === 50 ? "needle-b" : `lane-${at}`, `Message ${at}`),
    ),
  );
  const group = toolGroups(row.items!)[0]!;
  expect(group.type).toBe("sendGroup");
  if (group.type !== "sendGroup") return;
  const key = sendGroupDisclosureKey(group);
  const sessionId = "find-target-chat";
  setSentPage(sessionId, key, row.id, 1);
  setSentPageFind(sessionId, key, row.id, { needle: "needle-a" });
  const firstSignature = sentPageStateSignature(sessionId, key);
  expect(sentPageView(sessionId, key, group.entries).mounted).toEqual([40]);
  setSentPageFind(sessionId, key, row.id, { needle: "needle-b" });
  expect(sentPageStateSignature(sessionId, key)).not.toBe(firstSignature);
  expect(sentPageView(sessionId, key, group.entries).mounted).toEqual([50]);
});

test("opening the parent run leaves its send group closed", async () => {
  const row = run("run-with-sends", [send("send-1", "lane-a", "Message")]);
  const stretch = runStretches(row, toolGroups(row.items!))[0]!;
  await setLine("run-with-sends-chat", runDisclosureKey(stretch, row.id), true);
  expect(estimate(row, "run-with-sends-chat")).toBe(LINE);
});

test("an opened sub-session send estimates its message body", async () => {
  const row = run("mixed-subsession-send", [read("read-1", "a.ts"), subsessionSend("subsend-1", "A message body")]);
  const sessionId = "mixed-subsession-send-chat";
  const runKey = keyOf(row);
  await setLine(sessionId, runKey, true);
  const closedSend = estimate(row, sessionId);
  await setLine(sessionId, "send:subsend-1", true);
  expect(estimate(row, sessionId)).toBeGreaterThan(closedSend);
});

test("a mixed send group keeps message-card and sub-session entries in its page view", () => {
  const card: AcpmuxActivity = {
    kind: "tool",
    text: "SendMessage",
    tool: {
      id: "card",
      title: "SendMessage",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ to: "lane-x", message: "Card message" }),
    },
  };
  const subsession: AcpmuxActivity = {
    kind: "tool",
    text: "mcp__cmux-subsessions__send_message",
    tool: {
      id: "sub",
      title: "mcp__cmux-subsessions__send_message",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ sessionId: "child-1", text: "Sub-session message" }),
      output: JSON.stringify({ delivery: "queued" }),
    },
  };
  const row = run("mixed-pages", [card, send("shell", "lane-y", "Shell message"), subsession]);
  const group = toolGroups(row.items!)[0]!;
  expect(group.type).toBe("sendGroup");
  if (group.type !== "sendGroup") return;
  const view = sentPageView("mixed-pages-chat", sendGroupDisclosureKey(group), group.entries);
  expect(view.mounted).toEqual([0, 1, 2]);
  expect(group.entries.map((entry) => entry.type)).toEqual(["message", "send", "subsession"]);
});

test("a folded run line the reader opened is estimated at its open height, and closed again at its line", async () => {
  const row = run("mixed", [read("r1", "a.ts"), read("r2", "b.ts"), command("c1", "bun test")]);
  expect(estimate(row, "opened-run")).toBe(LINE);
  await setLine("opened-run", keyOf(row), true);
  // "Read 2 files and ran a command" opened: its line, the fold's 4px and three one-line steps (TRANSCRIPT_LINE_ROW).
  expect(estimate(row, "opened-run")).toBe(LINE + 4 + 3 * LINE);
  await setLine("opened-run", keyOf(row), false);
  expect(estimate(row, "opened-run")).toBe(LINE);
  // Another chat's choice is not this one's.
  expect(estimate(row, "another-chat")).toBe(LINE);
});

test("an opened group is estimated at its line over its steps, kept to the 224px scroll box", async () => {
  const commands = (id: string, n: number) =>
    run(
      id,
      Array.from({ length: n }, (_, at) => command(`${id}-${at}`, `echo ${at}`)),
    );
  const six = commands("six", 6);
  const thirty = commands("thirty", 30);
  await setLine("opened-group", keyOf(six), true);
  await setLine("opened-group", keyOf(thirty), true);
  // "Ran 6 commands" opened: drawn LINE + 4 + 6 lines. "Ran 30 commands" opened: drawn LINE + 4 + 224, its steps scrolling
  // in the box, never LINE + 4 + 30 lines.
  expect(estimate(six, "opened-group")).toBe(LINE + 4 + 6 * LINE);
  expect(estimate(thirty, "opened-group")).toBe(LINE + 4 + 224);
});

test("an opened edits group is estimated at its files' diff cards, not its closed line", async () => {
  const edit = (id: string, file: string, oldText: string, newText: string): AcpmuxActivity => ({
    kind: "tool",
    text: `Edit ${file}`,
    tool: {
      id,
      title: `Edit ${file}`,
      kind: "edit",
      status: "completed",
      locations: [{ path: file }],
      diffs: [{ path: file, oldText, newText }],
    },
  });
  const row = run("edits", [
    edit("e1", "/src/retry.ts", "export const a = 1;\n", "export const a = 2;\nexport const b = 3;\n"),
    edit("e2", "/src/policy.ts", "export const c = 1;\n", "export const c = 2;\n"),
  ]);
  expect(estimate(row, "opened-edits")).toBe(LINE);
  await setLine("opened-edits", keyOf(row), true);
  // Settings > Advanced > Experiments > Expanded Edits Estimate off (the default): the old estimate, its line.
  expect(estimate(row, "opened-edits")).toBe(LINE);
  setExperimentSwitches({ expandedEditsEstimate: true });
  // "Edited 2 files" opened: its line, the fold's 4px, and per file its card's 4px and 8px margins, 32px
  // head and 18px rows (3, then 2) over the 6px scrollbar lane WebKit keeps (no CSS here: WebKit's).
  // Before, its closed line alone: the rows under it were placed 194px too high (drawn 216 in WebKit).
  expect(estimate(row, "opened-edits")).toBe(LINE + 4 + (4 + 32 + 3 * 18 + 6 + 8) + (4 + 32 + 2 * 18 + 6 + 8));
});

// The chat's view opens what Normal keeps closed (transcriptView.ts): Verbose every run, group and call's output, Thinking a
// run that holds a thought. The estimate read Normal's defaults in every view, so at Verbose each finished run drew its
// 224px box under a line estimated closed, and grew by 228px as it mounted above a reader scrolling up (Leo, 2026-12-10,
// of Lucas's screen: "a lot of tool calls in the transcript e.g. from gemini and scrolling up will cause hitches up and
// down a little bit"). The bench probe at a 520px pane: every Verbose run row 228px over its estimate.
test("at Verbose a folded run is estimated open, and the reader's choice there is Verbose's own", async () => {
  const thirty = run(
    "verbose-thirty",
    Array.from({ length: 30 }, (_, at) => command(`verbose-${at}`, `echo ${at}`)),
  );
  expect(estimate(thirty, "verbose-chat")).toBe(LINE);
  await setLevel("verbose-chat", "verbose");
  expect(estimate(thirty, "verbose-chat")).toBe(LINE + 4 + 224);
  // Closed in Verbose: closed there, and Normal keeps its own (closed by default).
  await setLine("verbose-chat", keyOf(thirty), false);
  expect(estimate(thirty, "verbose-chat")).toBe(LINE);
  await setLevel("verbose-chat", "normal");
  expect(estimate(thirty, "verbose-chat")).toBe(LINE);
  // Opened in Normal: open in Normal only; Verbose finds its own choice (closed) where it was left.
  await setLine("verbose-chat", keyOf(thirty), true);
  expect(estimate(thirty, "verbose-chat")).toBe(LINE + 4 + 224);
  await setLevel("verbose-chat", "verbose");
  expect(estimate(thirty, "verbose-chat")).toBe(LINE);
  // Another chat at Normal is not this one.
  expect(estimate(thirty, "another-chat")).toBe(LINE);
});

test("at Thinking a run holding a thought is estimated open, one without stays its line", async () => {
  const thought: AcpmuxActivity = {
    kind: "thought",
    text: "**Checking the retry**\n\nThe flaky step retries before its timeout fires, so the scheduler runs it twice under load.",
    startedAt: 0,
    endedAt: 9000,
  } as AcpmuxActivity;
  const holds = run("thinking-holds", [read("t1", "a.ts"), thought, command("t2", "bun test")]);
  const plain = run("thinking-plain", [read("p1", "a.ts"), command("p2", "bun test")]);
  await setLevel("thinking-chat", "thinking");
  expect(estimate(plain, "thinking-chat")).toBe(LINE);
  // Its line, the fold's 4px, a line per call and the thought's line over its opened text.
  expect(estimate(holds, "thinking-chat")).toBeGreaterThan(LINE + 4 + 3 * LINE);
});
