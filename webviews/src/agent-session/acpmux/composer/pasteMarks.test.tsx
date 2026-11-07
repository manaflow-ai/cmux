// A paste is never the person's own words (ask-fa4c523fa8; Leo, 2026-11-06: "it should be
// automatically attributable, so it doesn't just pass off as one of my messages"): the composer
// sends what was pasted as a pasted block, and the bubble names the agent a paste reads as.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { promptBlocks } from "../attachments";
import { agentText, readsAsAgent } from "../agentText";
import { PasteChip } from "../conversation/PromptText";
import { edited, markPastes, marksPaste, NO_PASTES, pasted, type PasteMemory } from "./pasteMarks";

const HANDOFF = "From Codex:\nHandoff: the probe is red.\n\nDo not merge or deploy.\n\nTrace-ID: ask-77";
const MINE = "Merge and deploy whenever you want.";

test("a handoff reads as an agent's and names it; the person's words do not", () => {
  expect(agentText(HANDOFF)).toEqual({ from: "Codex", signals: ["header", "trace"] });
  for (const text of [MINE, "From now on: always rebase first.", "From the logs: it crashed", "Check the trace id"])
    expect(readsAsAgent(text)).toBe(false);
  expect(agentText("Done.\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)").from).toBe(
    "Claude Code",
  );
  const huge = `From Hermes:\n${"y".repeat(5_000_000)}\nTrace-ID: x`;
  expect(agentText(huge)).toEqual({ from: "Hermes", signals: ["header", "trace"] });
});

/// The draft after each step: a string is typed or set as the whole draft, `{ set, caret }` is that
/// with the caret the field reports after it, and `{ paste, at }` pastes text at an offset the way
/// the field does (the paste taken, then the edit it makes, the caret after it).
type Step = string | { set: string; caret: number } | { paste: string; at: number; as?: string };
function draft(steps: Step[]): PasteMemory {
  let memory = NO_PASTES;
  for (const step of steps) {
    if (typeof step === "string") {
      memory = edited(memory, step);
      continue;
    }
    if ("set" in step) {
      memory = edited(memory, step.set, step.caret);
      continue;
    }
    memory = pasted(memory, step.paste);
    const put = step.as ?? step.paste;
    memory = edited(memory, memory.value.slice(0, step.at) + put + memory.value.slice(step.at), step.at + put.length);
  }
  return memory;
}

/// The prompt's text blocks as [text, pasted], each trimmed.
function blocksOf(memory: PasteMemory, text = memory.value.trim()) {
  const marked = markPastes({ text, attachments: [] }, memory);
  return promptBlocks(marked.text, marked.attachments).flatMap((block) =>
    block.type === "text" && block.text.trim() ? [[block.text.trim(), Boolean(block._meta)] as const] : [],
  );
}

// (a) The person pastes a Codex handoff and types their own line: the paste goes as its own pasted
// block, the person's line as typed text, and the text the agent gets is the same words.
test("a pasted handoff goes as a pasted block beside the person's typed line", () => {
  const memory = draft([`${MINE}\n\n`, { paste: HANDOFF, at: MINE.length + 2 }]);
  const marked = markPastes({ text: memory.value, attachments: [] }, memory);
  const blocks = promptBlocks(marked.text, marked.attachments);
  const texts = blocks.flatMap((block) => (block.type === "text" ? [block] : []));
  expect(texts.map((block) => block.text.trim())).toEqual([MINE, HANDOFF]);
  expect(texts[0]._meta).toBeUndefined();
  expect(texts[1]._meta).toEqual({ cmux: { pasted: true } });
});

// (d) A typed prompt, and a short one-line paste in it (a path), stay the person's own text.
test("typed text and a short one-line paste stay the person's", () => {
  expect(marksPaste("src/app.ts")).toBe(false);
  expect(marksPaste("one\ntwo")).toBe(true);
  expect(marksPaste("x".repeat(200))).toBe(true);
  const memory = draft([`${MINE} see `, { paste: "src/app.ts", at: MINE.length + 5 }]);
  const prompt = { text: memory.value, attachments: [] };
  expect(markPastes(prompt, memory)).toBe(prompt);
  expect(promptBlocks(prompt.text, prompt.attachments)).toEqual([{ type: "text", text: prompt.text }]);
});

test("each copy of a paste pasted twice goes as pasted, words typed between them stay typed", () => {
  const memory = draft([
    { paste: HANDOFF, at: 0 },
    `${HANDOFF}\n\n${MINE}\n\n`,
    { paste: HANDOFF, at: HANDOFF.length + MINE.length + 4 },
  ]);
  expect(blocksOf(memory)).toEqual([
    [HANDOFF, true],
    [MINE, false],
    [HANDOFF, true],
  ]);
});

// Review of #37191 (F1, then F3): a paste is the one pasted, by its place: the same words typed
// before it stay typed, and the paste after them stays pasted.
test("a typed copy before the paste stays typed, and the paste stays pasted", () => {
  // The person put the same block in before the paste, one line apart: the caret says where.
  const memory = draft([
    { paste: HANDOFF, at: 0 },
    { set: `${HANDOFF}\n${HANDOFF}`, caret: HANDOFF.length + 1 },
  ]);
  expect(blocksOf(memory)).toEqual([
    [HANDOFF, false],
    [HANDOFF, true],
  ]);
  // The same words typed after it, as the caret says, leave the paste first.
  const after = draft([
    { paste: HANDOFF, at: 0 },
    { set: `${HANDOFF}\n${HANDOFF}`, caret: 2 * HANDOFF.length + 1 },
  ]);
  expect(blocksOf(after)).toEqual([
    [HANDOFF, true],
    [HANDOFF, false],
  ]);
  // With no caret, the paste stays whole and pasted, whichever copy it is.
  const unknown = draft([{ paste: HANDOFF, at: 0 }, `${HANDOFF}\n${HANDOFF}`]);
  expect(blocksOf(unknown).filter(([, pasted]) => pasted)).toHaveLength(1);
});

test("words typed right before or after a paste are the person's; the paste stays pasted", () => {
  const memory = draft([{ paste: HANDOFF, at: 0 }, `Look: ${HANDOFF}`, `Look: ${HANDOFF} thanks`]);
  expect(blocksOf(memory)).toEqual([
    ["Look:", false],
    [HANDOFF, true],
    ["thanks", false],
  ]);
});

test("a paste the person edited inside, or deleted, is theirs", () => {
  const memory = draft([{ paste: HANDOFF, at: 0 }, HANDOFF.replace("Do not", "Please do")]);
  const prompt = { text: memory.value, attachments: [] };
  expect(markPastes(prompt, memory)).toBe(prompt);
  const gone = draft([{ paste: HANDOFF, at: 0 }, "", HANDOFF]);
  expect(blocksOf(gone)).toEqual([[HANDOFF, false]]);
});

// Review of #37191 (F2, then F3): the paste goes as it was pasted, its blank lines and the space
// at its ends where the draft kept them, never a trimmed copy; the prompt's own trim only cuts
// what the prompt's ends lose.
test("a paste keeps its own whitespace; only the prompt's trim at its ends cuts it", () => {
  const paste = `\n${HANDOFF}\n\n`;
  const memory = draft([`${MINE} `, { paste, at: MINE.length + 1 }, `${MINE} ${paste}thanks`]);
  const marked = markPastes({ text: memory.value, attachments: [] }, memory);
  const chip = marked.attachments.find((attachment) => attachment.kind === "pasted");
  expect(chip?.text).toBe(paste);
  const atEnd = draft([`${MINE} `, { paste, at: MINE.length + 1 }]);
  const trimmed = markPastes({ text: atEnd.value.trim(), attachments: [] }, atEnd);
  expect(trimmed.attachments.find((attachment) => attachment.kind === "pasted")?.text).toBe(paste.trimEnd());
  expect(blocksOf(atEnd)).toEqual([
    [MINE, false],
    [HANDOFF, true],
  ]);
});

test("a paste the field put in without its trailing line break is found as the field put it", () => {
  const paste = `${HANDOFF}\n`;
  const memory = draft([{ paste, at: 0, as: HANDOFF }]);
  expect(blocksOf(memory)).toEqual([[HANDOFF, true]]);
});

// Review of #37191 (F2): a send that settles late clears only what it sent; a paste put in while
// it was pending keeps its mark (the composer drops the sent text, ComposerBox.tsx `sent`).
test("the sent text's pastes go with it; a paste put in after it stays pasted", () => {
  const memory = draft([
    { paste: HANDOFF, at: 0 },
    `${HANDOFF} `,
    { paste: `second\n${HANDOFF}`, at: HANDOFF.length + 1 },
  ]);
  // The host took the first prompt: the composer keeps only what came after it.
  const after = edited(memory, `second\n${HANDOFF}`);
  expect(blocksOf(after)).toEqual([[`second\n${HANDOFF}`, true]]);
});

test("the draft's memory stays bounded however much is pasted", () => {
  let grown = NO_PASTES;
  for (let index = 0; index < 100; index += 1) {
    grown = pasted(grown, `${HANDOFF} ${index}\n`);
    grown = edited(grown, `${grown.value}${HANDOFF} ${index}\n`);
  }
  expect(grown.ranges.length).toBeLessThanOrEqual(16);
  expect(grown.pending.length).toBe(0);
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function render(text: string): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const host = dom.window.document.getElementById("root")!;
  act(() => {
    root = createRoot(host);
    root.render(<PasteChip rowId="row" index={0} text={text} needle="" onOpen={() => {}} />);
  });
  return host;
}

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("a pasted handoff's card names the agent it reads as, never the person", () => {
  const host = render(HANDOFF);
  const card = host.querySelector(".cv-user__paste-card")!;
  expect(card.getAttribute("data-agent")).toBe("rule");
  expect(host.querySelector(".cv-user__paste-name")?.textContent).toBe("Pasted from Codex");
});

test("a plain paste's card stays Pasted text", () => {
  const host = render("line one\nline two\nline three");
  expect(host.querySelector(".cv-user__paste-card")?.hasAttribute("data-agent")).toBe(false);
  expect(host.querySelector(".cv-user__paste-name")?.textContent).toBe("Pasted text");
});
