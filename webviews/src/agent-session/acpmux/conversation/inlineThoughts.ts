// Reasoning a model wrote into its reply's text rather than the harness's thought channel: Gemini
// through an OpenAI-compatible endpoint wraps its thought summaries in `<thought>` tags, DeepSeek
// R1, Qwen, MiniMax, GLM and Kimi write `<think>` blocks, and a chat template that opened the block
// in the prompt leaves only the closing `</think>`. The pane drew those words as the reply, so a
// finished turn's answer held the model's thinking beside its closed "Worked for", and a running
// turn's every step drew it in the open. Read out of the text, each block draws as a thought does
// (an activity row with a thought item: folded, under the turn's fold), whatever the harness or the
// model, and the reply keeps only what the model said to the person.
import type { AcpmuxRow } from "../model";
import { RowMemo } from "../../shared/rowMemo";

/// One stretch of an assistant row's text: the model's reasoning, or its words to the person.
export type InlinePart = { thought: boolean; text: string };

/// The tag names models wrap their reasoning in.
const NAMES = "think|thinking|thought|reasoning";
/// An opening tag at the start of a line (spaces before it aside): a tag inside a sentence or inline
/// code (`` `<think>` ``) is the model writing about tags, never one.
const OPEN = new RegExp(`^[ \\t]*<(${NAMES})>`, "i");
/// A closing tag with no opening one before it, alone at the start of a line: the template opened the
/// block, so everything before it was reasoning.
const ORPHAN_CLOSE = new RegExp(`^[ \\t]*</(${NAMES})>`, "i");
/// A fenced code block's fence: tags inside one are code.
const FENCE = /^[ \t]*(```|~~~)/;

/// `text` as its reasoning and its reply, in order; undefined when it holds no reasoning block. An
/// opening tag never closed (yet) makes the rest reasoning: the model is still thinking.
export function inlineParts(text: string): InlinePart[] | undefined {
  if (!text.includes("<")) return undefined;
  const parts: InlinePart[] = [];
  const push = (thought: boolean, part: string) => {
    if (!part) return;
    const last = parts.at(-1);
    if (last && last.thought === thought) last.text += part;
    else parts.push({ thought, text: part });
  };
  let fence: string | undefined;
  let at = 0;
  let from = 0;
  let found = false;
  while (at < text.length) {
    const end = text.indexOf("\n", at);
    const lineEnd = end < 0 ? text.length : end + 1;
    const line = text.slice(at, lineEnd);
    const fenced = FENCE.exec(line);
    if (fenced) {
      if (fence === undefined) fence = fenced[1];
      else if (fenced[1] === fence) fence = undefined;
      at = lineEnd;
      continue;
    }
    if (fence !== undefined) {
      at = lineEnd;
      continue;
    }
    const orphan = !found && ORPHAN_CLOSE.exec(line);
    if (orphan) {
      // Everything before the line's close is reasoning; the rest of the line goes on as reply.
      push(true, text.slice(from, at));
      found = true;
      at += orphan[0].length;
      from = at;
      continue;
    }
    const open = OPEN.exec(line);
    if (!open) {
      at = lineEnd;
      continue;
    }
    found = true;
    push(false, text.slice(from, at));
    const bodyStart = at + open[0].length;
    const close = new RegExp(`</${open[1]}>`, "i").exec(text.slice(bodyStart));
    if (!close) {
      push(true, text.slice(bodyStart));
      from = at = text.length;
      break;
    }
    push(true, text.slice(bodyStart, bodyStart + close.index));
    at = from = bodyStart + close.index + close[0].length;
  }
  if (!found) return undefined;
  push(false, text.slice(from));
  return parts
    .map((part) => ({ thought: part.thought, text: part.thought ? part.text.trim() : part.text.replace(/^\s+/, "") }))
    .filter((part) => part.text.trim());
}

const split = new RowMemo<AcpmuxRow, readonly AcpmuxRow[] | null>();

/// An assistant row with reasoning in its text (``inlineParts``) as the rows it draws: each block of
/// reasoning an activity row holding one thought, each stretch of reply an assistant row, in order.
/// The last reply keeps the row's own id, so the answer, its actions and its fold keys stay the
/// row's; the pieces before it take ids under it. Undefined for any other row. One answer per row
/// object.
export function inlineThoughtRows(row: AcpmuxRow): readonly AcpmuxRow[] | undefined {
  if (row.kind !== "assistant" || !row.text) return undefined;
  const known = split.get(row);
  if (known !== undefined) return known ?? undefined;
  const parts = inlineParts(row.text);
  const rows = parts ? piecesOf(row, parts) : null;
  split.set(row, rows);
  return rows ?? undefined;
}

function piecesOf(row: AcpmuxRow, parts: readonly InlinePart[]): AcpmuxRow[] {
  const lastSaid = parts.findLastIndex((part) => !part.thought);
  const { assistantPhase: _phase, textComplete: _complete, text: _text, ...rest } = row;
  return parts.map((part, index) => {
    const streaming = row.streaming === true && index === parts.length - 1;
    if (!part.thought)
      return {
        ...row,
        id: index === lastSaid ? row.id : `${row.id}:said-${index}`,
        text: part.text,
        ...(row.streaming !== undefined && { streaming }),
      };
    return {
      ...rest,
      id: `${row.id}:thought-${index}`,
      kind: "activity",
      toolCount: 0,
      items: [{ kind: "thought", text: part.text }],
      ...(row.streaming !== undefined && { streaming }),
    };
  });
}
