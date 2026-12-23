// l10n-allow-file: test fixtures.
import { act, type ReactNode } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, test } from "bun:test";
import {
  metalRowsHarness,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { editableTurns, promptTurns } from "../conversation/editPrompt";
import { installMessageMenuReporter, latestForkSeq, setMessageMenuSource } from "../conversation/messageMenu";
import { stopReadingAloud } from "../conversation/readAloud";
import { TranscriptReadOnly } from "../conversation/readOnly";
import { TurnActionsContext, type TurnActions } from "../conversation/turnActions";
import { translate } from "../i18n";
import type { AcpmuxRow } from "../model";
import { SimBuilder, type SimScenario } from "../sim/script";
import { setBookmarkTransport } from "../threadMinimap/bookmarks";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { rowKind } from "../virtualTranscriptModel";
import type { MetalButton } from "./schema";

let open: MetalRowsHarness | undefined;
const undo: (() => void)[] = [];
afterEach(async () => {
  await open?.close();
  open = undefined;
  for (const back of undo.splice(0)) back();
});

const forked: number[] = [];
/** What the pane gives its transcript, from the rows it draws. */
const pane = (more: Partial<TurnActions> = {}) => {
  forked.length = 0;
  return (transcript: ReactNode) => {
    const rows = open?.rows() ?? [];
    const actions: TurnActions = {
      fork: (seq) => void forked.push(seq),
      forkAny: true,
      forkSeq: latestForkSeq(rows),
      promptTurns: promptTurns(rows),
      edit: { seqs: editableTurns(rows, true), send: async () => true },
      ...more,
    };
    return <TurnActionsContext.Provider value={actions}>{transcript}</TurnActionsContext.Provider>;
  };
};
const chat = async (scenario: SimScenario, options: HarnessOptions) =>
  (open = await metalRowsHarness(scenario, { markdown: true, ...options }));
const lastStep = (scenario: SimScenario) => scenario.steps.length - 1;

const twoTurns = (name: string) => {
  const b = new SimBuilder(name, "a turn that ended, then one that runs");
  b.prompt("Water the ferns.").tool("fill can").say("The ferns are wet.").turnEnd();
  return b.prompt("Now the beans.").tool("fill can again").say("The beans are wet.").turnEnd().build();
};

/** A button in one line, as it is named for a screen reader; `*`: it is set. */
const said = ({ label, tip = "off", disabled, on }: MetalButton) =>
  (disabled ? `${label}: ${tip}` : label) + (on ? "*" : "");
const appButtons = () =>
  open!.app.rows.flatMap(({ k, id, buttons = [], at }) =>
    k === "prompt" || k === "footer" ? [[id, ...buttons.map(said), at]] : [],
  );
/** The same of the rows as React draws them. */
async function pageButtons(scenario: SimScenario, around: (transcript: ReactNode) => ReactNode) {
  const { defaultRegistry } = await import("../rows/registry");
  const page = document.createElement("section");
  const root = createRoot(page);
  const rows = open!.rows().filter(({ kind }) => kind === "user" || kind === "turnSummary");
  await act(async () =>
    root.render(
      around(
        <PromptMarksSession.Provider value={scenario.sessionId}>
          {rows.map((row) => {
            const Row = defaultRegistry[rowKind(row)]!;
            return (
              <article key={row.id}>
                <Row row={row} sessionId={scenario.sessionId} expanded={false} onToggleActivity={() => {}} />
              </article>
            );
          })}
        </PromptMarksSession.Provider>,
      ),
    ),
  );
  const read = rows.map((row, at) => {
    const drawn = page.children[at]!.querySelector(".cv-message-footer-row");
    const buttons = [...(drawn?.querySelectorAll("button") ?? [])].map(
      (button) => button.getAttribute("aria-label")! + (button.getAttribute("aria-pressed") === "true" ? "*" : ""),
    );
    return [row.id, ...buttons, drawn?.querySelector("time") ? row.at : undefined];
  });
  await act(async () => root.unmount());
  return read;
}

/** acpmux's marks, with nothing marked at first. */
function marks() {
  const kept = new Set<number>();
  const set: [number, boolean][] = [];
  setBookmarkTransport({
    get: async () => ({ bookmarks: [...kept] }),
    set: async (_, seq, on) => {
      set.push([seq, on]);
      if (on) kept.add(seq);
      else kept.delete(seq);
      return { bookmarks: [...kept] };
    },
  });
  undo.push(() => setBookmarkTransport(undefined));
  return set;
}

test("the app has the buttons and the time React draws under each message, while its turn runs and after", async () => {
  const scenario = twoTurns("offers");
  const around = pane();
  const set = marks();
  await chat(scenario, { around });
  const running = scenario.steps.map(({ label }) => label).lastIndexOf("turn_end") - 1;
  await open!.at(running);
  expect(appButtons()).toEqual(await pageButtons(scenario, around));
  const later = "Available when this turn ends";
  expect(appButtons().at(-1)!.slice(1, -1)).toEqual([
    "Copy",
    `Edit: ${later}`,
    `Fork from here: ${later}`,
    "Bookmark this turn",
  ]);
  const [first] = open!.app.rows;

  await open!.at(lastStep(scenario));
  expect(appButtons()).toEqual(await pageButtons(scenario, around));
  const prompts = open!.app.rows.filter(({ k }) => k === "prompt");
  expect(prompts[1]!.buttons!.map(({ id, disabled }) => [id, disabled])).toEqual([
    ["copy", undefined],
    ["edit", undefined],
    ["fork", undefined],
    ["bookmark", undefined],
  ]);
  // The other turn's end is nothing to the first.
  expect(open!.app.rows[0]).toBe(first!);

  const copied: string[] = [];
  const clipboard = { writeText: async (text: string) => void copied.push(text) };
  Object.defineProperty(open!.dom.window.navigator, "clipboard", { value: clipboard });
  await open!.press(prompts[1]!.id, "copy");
  expect(copied).toEqual(["Now the beans."]);
  await open!.press(prompts[1]!.id, "fork");
  expect(forked).toEqual([promptTurns(open!.rows()).get(prompts[1]!.id)!]);
  await open!.press(prompts[1]!.id, "bookmark");
  expect(set.map(([, on]) => on)).toEqual([true]);
  expect(appButtons().flat()).toContain("Remove bookmark*");
  expect(appButtons()).toEqual(await pageButtons(scenario, around));
  await open!.press(prompts[1]!.id, "bookmark");
  expect(appButtons().flat()).not.toContain("Remove bookmark*");
});

test("a chat that forks only from its latest reply says so under the others", async () => {
  const scenario = twoTurns("latest");
  const around = pane({ forkAny: false });
  await chat(scenario, { around });
  await open!.at(lastStep(scenario));
  expect(appButtons()).toEqual(await pageButtons(scenario, around));
  const why = "This agent can fork only from its latest reply";
  expect(appButtons().map((row) => row.find((one) => String(one).startsWith("Fork")))).toEqual([
    `Fork from here: ${why}`,
    `Fork from here: ${why}`,
    "Fork from here",
    "Fork from here",
  ]);
  await open!.press(open!.app.rows[0]!.id, "fork");
  expect(forked).toEqual([]);
});

const row = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 1_000,
  ...fields,
});

test("a turn with no answer has its buttons over the gap under it, and none where the chat ends", async () => {
  const ended = [
    row("user-1", "user", { text: "Water the ferns.", at: 500 }),
    row("answer-1", "assistant", { text: "The ferns are wet." }),
    row("summary-2", "turnSummary", { seq: 2, status: "completed", durationMs: 5_000 }),
  ];
  let rows = ended;
  const scenario = new SimBuilder("quiet", "turns with nothing said").prompt("Water the ferns.").build();
  const around = pane();
  const set = marks();
  await chat(scenario, { around, rows: () => rows });
  const foot = async () => (await open!.at(lastStep(scenario))).find(({ id }) => id === "summary-2")!;
  expect(await foot()).toMatchObject({ k: "footer", quiet: true });
  expect(await foot()).not.toHaveProperty("buttons");
  expect(await foot()).not.toHaveProperty("at");

  // One that draws nothing comes between, then another prompt.
  rows = [...ended, row("hidden-1", "user", { incoming: { kind: "hidden" } })];
  expect(await foot()).not.toHaveProperty("buttons");
  rows = [...rows, row("user-3", "user", { text: "Now the beans." })];
  const now = await foot();
  expect(now).toMatchObject({ quiet: true, at: 1_000 });
  expect(now.buttons!.map(({ id }) => id)).toEqual(["fork", "pin"]);
  expect(now).not.toHaveProperty("above");
  await open!.press("summary-2", "pin");
  expect(set).toEqual([[2, true]]);
  expect((await foot()).buttons!.map(said)).toEqual(["Fork from here", "Unpin*"]);
  rows = ended;
  expect(await foot()).not.toHaveProperty("buttons");
});

test("a look that hides the times sends none", async () => {
  const scenario = twoTurns("untimed");
  await chat(scenario, { around: pane() });
  open!.dom.window.document.documentElement.dataset.transcriptTimestamps = "off";
  await open!.at(lastStep(scenario));
  expect(appButtons().map((one) => one.at(-1))).toEqual([undefined, undefined, undefined, undefined]);
});

test("a menu opens under the button where the app has it, and Fork with Option down is one", async () => {
  const scenario = twoTurns("menus");
  await chat(scenario, { around: pane() });
  const reports: Record<string, unknown>[] = [];
  const handler = { postMessage: (body: unknown) => void reports.push(body as Record<string, unknown>) };
  undo.push(installMessageMenuReporter(document, () => handler));
  setMessageMenuSource((rowId) => ({ rowId, text: "The beans are wet." }));
  undo.push(() => setMessageMenuSource(undefined));
  const rows = await open!.at(lastStep(scenario));
  const foot = rows.filter(({ k }) => k === "footer").at(-1)!;
  expect(foot.buttons!.find(({ id }) => id === "more")).toMatchObject({ menu: true, label: "More" });
  const fork = foot.buttons!.find(({ id }) => id === "fork")!;
  // What only a screen reader says is no tooltip.
  expect(fork.help).toBe(translate("turn.forkDetail"));
  expect(fork).not.toHaveProperty("tip");
  await open!.press(foot.id, "more", [40, 300, 24, 32]);
  const popUp = { left: 40, top: 300, right: 64, bottom: 332 };
  expect(reports).toEqual([expect.objectContaining({ text: "The beans are wet.", popUp })]);
  await open!.press(foot.id, "fork", [64, 300, 24, 32]);
  expect(reports.at(-1)).toMatchObject({ forkDestinations: open!.rows().at(-1)!.seq, popUp: { left: 64 } });
  expect(forked).toEqual([]);
  await open!.press(foot.id, "fork");
  expect(forked).toHaveLength(1);
});

test("a reply being read aloud says how to stop it", async () => {
  const scenario = twoTurns("aloud");
  await chat(scenario, { around: pane() });
  const spoken: unknown[] = [];
  const voice = { speak: (words: { text: string }) => void spoken.push(words.text), cancel: () => {} };
  Object.assign(open!.dom.window, { speechSynthesis: voice });
  const speech = globalThis as { SpeechSynthesisUtterance?: unknown };
  speech.SpeechSynthesisUtterance = class {
    constructor(readonly text: string) {}
  };
  undo.push(() => delete speech.SpeechSynthesisUtterance);
  const rows = await open!.at(lastStep(scenario));
  const { id } = rows.filter(({ k }) => k === "footer").at(-1)!;
  const speak = () => open!.app.rows.find((one) => one.id === id)!.buttons!.find((one) => one.id === "speak")!;
  expect(said(speak())).toBe("Read aloud");
  await open!.press(id, "speak");
  expect(spoken).toEqual(["The beans are wet."]);
  expect(said(speak())).toBe("Stop reading*");
  await act(async () => stopReadingAloud());
  await open!.settle();
  expect(said(speak())).toBe("Read aloud");
});

test("a message that waits has the buttons it can be taken back or sent now by, and no time", async () => {
  const b = new SimBuilder("waits", "a message that waits").prompt("Name the garden's trees.");
  b.say("The oak by the gate.", { chunks: 1 }).steer("and the ones by the pond", { readMs: false });
  const scenario = b.build();
  const back: string[] = [];
  const unsteer = async ({ text = "" }: AcpmuxRow) => {
    back.push(text);
    return "back" as const;
  };
  await chat(scenario, { around: pane({ unsteer }) });
  const rows = await open!.at(lastStep(scenario));
  const waits = rows.filter(({ k }) => k === "prompt").at(-1)!;
  expect(waits.buttons!.map(said)).toEqual(["Copy", "Edit message"]);
  expect(waits).not.toHaveProperty("at");
  const note = rows[rows.indexOf(waits) + 1]!;
  expect(note).toMatchObject({
    k: "note",
    label: "Send now",
    look: "send",
    trailing: true,
    toggle: expect.any(String),
  });
  expect(note).not.toHaveProperty("buttons");
  await open!.press(waits.id, waits.buttons![1]!.id);
  expect(back).toEqual(["and the ones by the pond"]);
  await open!.close();

  // An agent that cannot be made to read it sooner has it already: it is like any sent message.
  const around = pane({ canStepNow: false });
  await chat(scenario, { around });
  const sent = await open!.at(lastStep(scenario));
  const drawn = appButtons();
  expect(drawn).toEqual(await pageButtons(scenario, around));
  expect(drawn.at(-1)!.slice(1, 2)).toEqual(["Copy"]);
  expect(drawn.at(-1)!.at(-1)).toEqual(expect.any(Number));
  expect(sent.some(({ look }) => look === "send")).toBe(false);
});

test("a message on its way cannot be sent now, and a transcript that is only read says what it does", async () => {
  const delivery = { state: "sending", promptId: "p-1", sessionId: "s-1", sentAt: 0 } as const;
  const rows = [row("user-1", "user", { text: "Water the ferns.", delivery })];
  const scenario = new SimBuilder("sending", "a message on its way").prompt("Water the ferns.").build();
  await chat(scenario, { around: pane(), rows: () => rows });
  const shown = async () => {
    const [message, note] = await open!.at(lastStep(scenario));
    return [message!.buttons?.map(said), message!.at, note];
  };
  const now = await shown();
  expect(now.slice(0, 2)).toEqual([["Copy", "Edit message: off"], undefined]);
  expect(now[2]).toMatchObject({ label: "Send now", look: "send", trailing: true, quiet: true });
  expect(now[2]).not.toHaveProperty("toggle");
  await open!.close();

  const around = (transcript: ReactNode) => (
    <TranscriptReadOnly.Provider value>{transcript}</TranscriptReadOnly.Provider>
  );
  await chat(scenario, { around, rows: () => rows });
  const read = await shown();
  expect(read.slice(0, 2)).toEqual([["Copy"], undefined]);
  expect(read[2]).toMatchObject({ label: translate("prompt.delivery.sending"), trailing: true, quiet: true });
  for (const key of ["look", "toggle"]) expect(read[2]).not.toHaveProperty(key);
});
