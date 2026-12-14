import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { HomeMessage, HomeRun, HomeRunStep } from "../src/pages/home-channels/types";
import table from "../src/pages/home-channels/generated/strings.json";
import paneTable from "../src/pages/home-channels/generated/pane-strings.json";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { DetailToggle, readDetail } = await importWithDom(() => import("../src/pages/home-channels/presentation"));
const { runBlocks } = await importWithDom(() => import("../src/pages/home-channels/runBlocks"));
const { HomeToolGroup } = await importWithDom(() => import("../src/pages/home-channels/HomeToolGroup"));
const { RunTranscript } = await importWithDom(() => import("../src/pages/home-channels/RunTranscript"));
const { RunsContext } = await importWithDom(() => import("../src/pages/home-channels/RunCard"));
const { MessageRow } = await importWithDom(() => import("../src/pages/home-channels/MessageRow"));
const { RunBook } = await importWithDom(() => import("../src/pages/home-channels/runs"));
const { createStrings } = await importWithDom(() => import("../src/pages/shared/i18n"));

const strings = createStrings(table, ["en"]);
let dom: JSDOM;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let observerCallback: (entries: { isIntersecting: boolean }[]) => void;
let disconnected = 0;
function installDom() {
  dom = new JSDOM("<main id='root'></main>", { url: "https://cmux.test/", pretendToBeVisual: true });
  const globals = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
    __cmuxPaneStrings: paneTable,
    IntersectionObserver: class {
      constructor(callback: typeof observerCallback) {
        observerCallback = callback;
      }
      observe() {}
      disconnect() {
        disconnected++;
      }
    },
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.set(key, scope[key]);
    scope[key] = value;
  }
  disconnected = 0;
  const container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  return container;
}
afterEach(async () => {
  if (root) act(() => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});
const run: HomeRun = {
  id: "run",
  conversation: "c",
  author: "chief",
  status: "done",
  startedAt: 1,
  updatedAt: 2,
  endedAt: 2,
  rev: 1,
  stepCount: 7,
  turn: "turn",
  answers: ["question"],
};
const step = (id: string, kind: HomeRunStep["kind"], seq: number): HomeRunStep => ({
  id,
  kind,
  seq,
  at: seq,
  rev: 1,
  text: id,
  links: [],
  attachments: [],
  ...(kind === "tool"
    ? { status: "done" as const, tool: { name: "Bash", input: { command: `echo ${id}` }, files: [] } }
    : {}),
});
const steps = [
  step("first", "tool", 1),
  step("second", "tool", 2),
  step("reason", "thought", 3),
  step("progress", "talk", 4),
  step("report", "note", 5),
  step("third", "tool", 6),
  step("fourth", "tool", 7),
];

test("the mapper keeps every tool, thought, talk and note in sequence beyond the card tail", () => {
  const blocks = runBlocks(run, steps);
  expect(blocks.map((block) => block.kind)).toEqual(["tools", "thought", "talk", "note", "tools"]);
  expect(
    blocks.flatMap((block) =>
      block.kind === "tools" ? block.row.items!.map((item) => item.tool!.id) : [block.step.id],
    ),
  ).toEqual(steps.map((step) => step.id));
});

test("Home renders a grouped tool summary and keeps details behind it", async () => {
  const container = installDom();
  const tools = [
    { ...step("command", "tool", 1), tool: { name: "Bash", input: { command: "bun test" }, files: [] } },
    { ...step("read", "tool", 2), tool: { name: "Read", input: { file_path: "src/retry.ts" }, files: [] } },
    { ...step("loaded", "tool", 3), tool: { name: "ToolSearch", input: undefined, files: [] } },
  ];
  const block = runBlocks(run, tools)[0]!;
  expect(block.kind).toBe("tools");
  if (block.kind !== "tools") throw new Error("expected a tool block");
  await act(async () => root!.render(<HomeToolGroup row={block.row} steps={tools} agentNames={new Map()} collapsed />));
  const summary = container.querySelector(".lg-home-tool-summary")!;
  expect(summary.textContent).toContain("Ran 1 command, 1 read");
  expect(summary.textContent).toContain("bun test");
  expect(summary.textContent).not.toContain("ToolSearch");
  expect(container.querySelector(".lg-home-tool-group")?.hasAttribute("open")).toBe(false);
  expect(container.querySelector(".cv-tool")).toBeTruthy();
});

test("the detail control defaults to Messages, persists per conversation, and restores on remount", async () => {
  const container = installDom();
  const render = (conversation: string) =>
    act(async () => root!.render(<DetailToggle conversation={conversation} strings={strings} />));
  const button = (name: string) =>
    [...container.querySelectorAll("button")].find((button) => button.textContent === name)!;
  await render("c1");
  expect(button("Messages").getAttribute("aria-pressed")).toBe("true");
  expect([...container.querySelectorAll("button")].map((button) => button.textContent)).toEqual([
    "Messages",
    "Normal",
    "Thinking",
    "Verbose",
  ]);
  await act(async () => button("Thinking").click());
  expect(readDetail("c1")).toBe("thinking");
  await render("c2");
  expect(button("Messages").getAttribute("aria-pressed")).toBe("true");
  await act(async () => root!.unmount());
  root = createRoot(container);
  await render("c1");
  expect(button("Thinking").getAttribute("aria-pressed")).toBe("true");
  await act(async () => button("Messages").click());
  expect(readDetail("c1")).toBe("messages");
  expect(readDetail("c2")).toBe("messages");
});

test("inline steps load only while visible and the observer disconnects", async () => {
  installDom();
  const calls: string[] = [];
  const render = (rev: number) =>
    act(async () =>
      root!.render(
        <RunTranscript
          entry={{ run: { ...run, rev }, steps: [], complete: false }}
          strings={strings}
          agentNames={new Map()}
          onLoad={(run) => calls.push(run.id)}
        />,
      ),
    );
  await render(1);
  expect(calls).toEqual([]);
  await act(async () => observerCallback([{ isIntersecting: true }]));
  expect(calls).toEqual(["run"]);
  await act(async () => observerCallback([{ isIntersecting: false }]));
  await render(2);
  expect(calls).toEqual(["run"]);
  await act(async () => root!.unmount());
  root = undefined;
  expect(disconnected).toBe(1);
});

test("Normal places all steps above the reply and Messages restores the run card below", async () => {
  const container = installDom();
  const book = new RunBook();
  const reply: HomeMessage = {
    id: "reply",
    conversation: "c",
    author: "chief",
    clientMessageId: "turn",
    seq: 2,
    createdAt: 2,
    retracted: false,
    parts: [{ type: "text", text: "Final reply", mentions: [] }],
    reactions: [],
  };
  book.setSteps(run, steps, true);
  const render = (detail: "messages" | "normal" | "thinking") =>
    act(async () =>
      root!.render(
        <RunsContext.Provider value={{ book, strings, detail, onLoad: () => {}, onOpen: () => {} }}>
          <MessageRow
            message={reply}
            head={false}
            people={new Map()}
            strings={strings}
            timeFormat={new Intl.DateTimeFormat("en")}
            editing={false}
            onReact={() => {}}
          />
        </RunsContext.Provider>,
      ),
    );
  await render("normal");
  const transcript = container.querySelector(".lg-run-transcript")!;
  expect(transcript.textContent).toContain("progress");
  // Normal draws no reasoning (https://github.com/manaflow-ai/cmux/issues/66574); Thinking does.
  expect(transcript.textContent).not.toContain("reason");
  expect(transcript.textContent).toContain("report");
  expect(transcript.querySelectorAll(".lg-run-block")).toHaveLength(4);
  expect(container.querySelector(".lg-run-toggle")).toBeNull();
  expect(container.textContent!.indexOf("progress")).toBeLessThan(container.textContent!.indexOf("Final reply"));
  await render("thinking");
  expect(container.querySelector(".lg-run-transcript")!.textContent).toContain("reason");
  expect(container.querySelector(".lg-run-transcript")!.querySelectorAll(".lg-run-block")).toHaveLength(5);
  await render("messages");
  expect(container.querySelector(".lg-run-transcript")).toBeNull();
  expect(container.querySelector(".lg-run-toggle")).not.toBeNull();
  expect(container.querySelector(".hc-msg-main")!.lastElementChild!.classList.contains("lg-run")).toBe(true);
});

test("a Gemini run keeps its reasoning visible in Normal detail", async () => {
  const container = installDom();
  const book = new RunBook();
  const geminiRun: HomeRun = { ...run, id: "gemini-run", harness: "antigravity", model: "gemini-4-neon" };
  const reply: HomeMessage = {
    id: "m-gemini",
    conversation: "c",
    author: "chief",
    clientMessageId: "turn",
    seq: 2,
    createdAt: 2,
    retracted: false,
    parts: [{ type: "text", text: "Final reply", mentions: [] }],
    reactions: [],
  };
  book.setSteps(geminiRun, steps, true);
  await act(async () =>
    root!.render(
      <RunsContext.Provider value={{ book, strings, detail: "normal", onLoad: () => {}, onOpen: () => {} }}>
        <MessageRow
          message={reply}
          head={false}
          people={new Map()}
          strings={strings}
          timeFormat={new Intl.DateTimeFormat("en")}
          editing={false}
          onReact={() => {}}
        />
      </RunsContext.Provider>,
    ),
  );
  const transcript = container.querySelector(".lg-run-transcript")!;
  expect(transcript.textContent).toContain("reason");
  expect(transcript.querySelectorAll(".lg-run-block")).toHaveLength(5);
});

test("a silent completed summary remains discoverable in Transcript before hydration", () => {
  const book = new RunBook();
  book.setRuns([{ ...run, turn: undefined }]);
  const question = { id: "question", conversation: "c" } as HomeMessage;
  expect(book.liveFor(question)).toHaveLength(0);
  expect(book.liveFor(question, true).map((entry) => entry.run.id)).toEqual(["run"]);
});
