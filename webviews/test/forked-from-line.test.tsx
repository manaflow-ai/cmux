// A fork's "Forked from <chat>" line names the chat it came from with the session link chip a
// sender's name is, which opens that chat (#50086; Leo, 2026-11-22: "i also do wonder about the
// state of affairs of our forking behaviour and if it's as good as it can be"). Before, the line was
// plain muted text and nothing in the fork's tab led back to its parent.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { translatorFor } from "../src/agent-session/acpmux/i18n";
import { ForkedFromLine, forkedFromParts } from "../src/agent-session/acpmux/conversation/ForkedFromLine";
import { NoticeRow } from "../src/agent-session/acpmux/rows/NoticeRow";
import { SubsessionContext, SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import { type AcpmuxRow, gridMark, isStatusRow, layoutConversation } from "../src/agent-session/acpmux/model";
import { MARK_STATUS, transcriptGap } from "../src/agent-session/acpmux/transcriptGrid";

const t = translatorFor("en");
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

async function render(node: ReactNode): Promise<HTMLElement> {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  for (const [key, value] of Object.entries({
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    NodeFilter: dom.window.NodeFilter,
    IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, scope[key]);
    scope[key] = value;
  }
  const container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  await act(async () => root!.render(node));
  return container;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) scope[key] = value;
  saved.clear();
});

const CHAT = "Remember Codeword PELICAN-41";
const TEXT = t("notice.forkedFrom", { chat: CHAT });
const noop = () => {};

test("the chat's name in the line is cut out at its last mention", () => {
  expect(forkedFromParts(TEXT, CHAT)).toEqual([
    TEXT.slice(0, TEXT.indexOf(CHAT)),
    TEXT.slice(TEXT.indexOf(CHAT) + CHAT.length),
  ]);
  // A subagent's line ("Forked from <subagent> of <chat>") whose subagent name holds the chat's.
  expect(forkedFromParts("Forked from Plan of Plan.", "Plan")).toEqual(["Forked from Plan of ", "."]);
  expect(forkedFromParts("Forked from another chat.", CHAT)).toBeUndefined();
  expect(forkedFromParts(TEXT, "")).toBeUndefined();
});

test("a click on the chat's name in a fork's line opens the chat it was forked from, as a sender", async () => {
  const opened: string[] = [];
  const row = {
    id: "forked-from-9",
    version: 1,
    at: 0,
    kind: "notice",
    text: TEXT,
    forkedFrom: { parentId: "parent-id", chat: CHAT },
  };
  const container = await render(
    <SubsessionContext.Provider
      value={{ store: new SubsessionStore(), open: noop, openSender: (id) => void opened.push(id) }}
    >
      <NoticeRow row={row} onToggleActivity={noop} expanded={false} />
    </SubsessionContext.Provider>,
  );
  const line = container.querySelector(".cv-forked-from")!;
  expect(line.textContent).toBe(TEXT);
  const chip = line.querySelector<HTMLButtonElement>("button.cv-agent-tag.is-open")!;
  expect(chip.textContent).toBe(CHAT);
  expect(chip.getAttribute("aria-label")).toBe(t("subagents.open", { name: CHAT }));
  expect(chip.getAttribute("data-open-session")).toBe("parent-id");
  await act(async () => chip.click());
  expect(opened).toEqual(["parent-id"]);
});

test("without a way to open chats, or once the parent is gone, the line stays plain text", async () => {
  const plain = await render(<ForkedFromLine text={TEXT} forkedFrom={{ parentId: "parent-id", chat: CHAT }} />);
  expect(plain.querySelector("button")).toBeNull();
  expect(plain.textContent).toBe(TEXT);
  if (root) await act(async () => root!.unmount());
  const gone = await render(
    <SubsessionContext.Provider value={{ store: new SubsessionStore(), open: noop }}>
      <NoticeRow
        row={{ id: "f", version: 1, at: 0, kind: "notice", text: t("notice.forkedFromGone") }}
        onToggleActivity={noop}
        expanded={false}
      />
    </SubsessionContext.Provider>,
  );
  expect(gone.querySelector("button")).toBeNull();
});

// A fork's notice lines are one-line rows on the shared row metric, spaced as "Background task finished" is
// (Lucas, 2026-11-28: they drew 11px muted text, a block gap from the reply's footer and from each other).
test("a fork's notice lines draw as one-line rows, flush under the reply's footer and under each other", async () => {
  const forked = { id: "forked-from-9", version: 1, at: 0, kind: "notice", text: TEXT };
  const note = { id: "fork-note-9", version: 1, at: 0, kind: "notice", text: t("notice.forkFromTranscript") };
  for (const row of [forked, { ...forked, forkedFrom: { parentId: "parent-id", chat: CHAT } }, note]) {
    const container = await render(
      <SubsessionContext.Provider value={{ store: new SubsessionStore(), open: noop, openSender: noop }}>
        <NoticeRow row={row} onToggleActivity={noop} expanded={false} />
      </SubsessionContext.Provider>,
    );
    expect(container.querySelector(".cv-tools > .cv-tool > .cv-tool__text")?.textContent).toBe(row.text);
    expect(container.querySelector(".acpmux-muted")).toBeNull();
    await act(async () => root!.unmount());
    root = undefined;
  }
  const footer = {
    id: "sum",
    version: 1,
    at: 0,
    kind: "turnSummary",
    status: "completed",
    text: "Herb farro salad.",
  } as AcpmuxRow;
  expect(isStatusRow(forked)).toBe(true);
  expect(transcriptGap(gridMark(footer, undefined), gridMark(forked, footer))).toBe(0);
  expect(transcriptGap(gridMark(forked, footer), gridMark(note, forked))).toBe(0);
  expect(gridMark(note, forked)).toBe(MARK_STATUS);
});

// Review: the model measured a notice as Markdown (22.75 for a short one, hundreds of pixels for a long one)
// where the row draws one 32px line, or a long text's 20px lines with the row's air.
test("the layout gives a notice its drawn row's height: one line, or a long text's lines", () => {
  const short = { id: "n1", version: 1, at: 0, kind: "notice", text: t("notice.forkFromTranscript") } as AcpmuxRow;
  const long = {
    ...short,
    id: "n2",
    text: `Could not start the fork: ${"the harness refused the resume. ".repeat(12)}`,
  };
  const [one, wrapped] = layoutConversation([short, long], 520).heights;
  expect(one).toBe(32);
  expect(wrapped).toBeGreaterThan(32);
  expect((wrapped! - 10) % 20).toBe(0);
});

test("a fork of someone's shared chat names whose it was and the turn", async () => {
  const { forkedShare } = await import("../src/agent-session/acpmux/direct");
  expect(forkedShare({ from: "share", share: { owner: " Ana ", turn: 14 } })).toEqual({ owner: "Ana", turn: 14 });
  expect(t("notice.forkedFromShare", { owner: "Ana", turn: 14 })).toBe(
    "Forked from Ana's session at turn 14. Everything above is from that chat.",
  );
  // Not a share fork, or one without an owner or a turn: the plain fork lines stay.
  expect(forkedShare({ from: "transcript", share: { owner: "Ana", turn: 14 } })).toBeUndefined();
  expect(forkedShare({ from: "share", share: { owner: "", turn: 14 } })).toBeUndefined();
  expect(forkedShare({ from: "share", share: { owner: "Ana", turn: -1 } })).toBeUndefined();
  expect(forkedShare(undefined)).toBeUndefined();
});
