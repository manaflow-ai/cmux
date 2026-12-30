import type { AcpmuxRow } from "../model";

const NON_BLANK = /\S/;

function fastTrim(text: string | undefined): string {
  if (!text) return "";
  const len = text.length;
  const first = text.charCodeAt(0);
  const last = text.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return text;
  return text.trim();
}

function hasText(text: string | undefined | null): boolean {
  if (!text) return false;
  const first = text.charCodeAt(0);
  if (first > 32) {
    if (first < 127) return true;
    return NON_BLANK.test(text);
  }
  if (first !== 32 && (first < 9 || first > 13)) return true;
  const len = text.length;
  for (let index = 1; index < len; index += 1) {
    const cc = text.charCodeAt(index);
    if (cc > 32) {
      if (cc < 127) return true;
      return NON_BLANK.test(text.slice(index));
    }
    if (cc !== 32 && (cc < 9 || cc > 13)) return true;
  }
  return false;
}

/// Copy source text rather than rendered Markdown, including rows outside the virtual viewport.
export function transcriptCopyText(row: AcpmuxRow): string {
  let single: string | undefined;
  let parts: string[] | undefined;
  const rowText = fastTrim(row.text);
  if (rowText) single = rowText;
  const shell = row.shell;
  if (shell) {
    const cmd = fastTrim(shell.command);
    if (cmd) {
      const cmdLine = `$ ${cmd}`;
      if (single === undefined) single = cmdLine;
      else if (parts === undefined) parts = [single, cmdLine];
      else parts.push(cmdLine);
    }
    const out = fastTrim(shell.output);
    if (out) {
      if (single === undefined) single = out;
      else if (parts === undefined) parts = [single, out];
      else parts.push(out);
    }
    const err = fastTrim(shell.error);
    if (err) {
      if (single === undefined) single = err;
      else if (parts === undefined) parts = [single, err];
      else parts.push(err);
    }
  }
  const items = row.items;
  if (items) {
    for (let index = 0; index < items.length; index += 1) {
      const item = items[index]!;
      const itemText = fastTrim(item.text);
      if (itemText) {
        if (single === undefined) single = itemText;
        else if (parts === undefined) parts = [single, itemText];
        else parts.push(itemText);
      }
      const toolOut = fastTrim(item.tool?.output);
      if (toolOut) {
        if (single === undefined) single = toolOut;
        else if (parts === undefined) parts = [single, toolOut];
        else parts.push(toolOut);
      }
    }
  }
  return parts ? parts.join("\n") : (single ?? "");
}

/// Whether `transcriptCopyText(row)` would be non-empty, without trimming or joining the row's
/// text. Each visible row asks this on every scroll frame, and a tool row's output can be large.
export function hasTranscriptCopyText(row: AcpmuxRow): boolean {
  if (hasText(row.text)) return true;
  const shell = row.shell;
  if (shell) {
    if (hasText(shell.command) || hasText(shell.output) || hasText(shell.error)) return true;
  }
  const items = row.items;
  if (items) {
    for (let index = 0; index < items.length; index += 1) {
      const item = items[index]!;
      if (hasText(item.text) || hasText(item.tool?.output)) return true;
    }
  }
  return false;
}

/// turnView gives the footer its answer's text for its Copy button. A selected range that
/// includes that answer has already copied it; a footer selected on its own still copies it.
/// Track the answer within its turn instead of deduplicating text across unrelated messages.
export function transcriptRangeText(rows: readonly AcpmuxRow[], rowIds: readonly string[]): string {
  const idCount = rowIds.length;
  if (idCount === 0 || rows.length === 0) return "";
  const singleId = idCount === 1 ? rowIds[0]! : undefined;
  const selected = idCount === 1 ? undefined : new Set(rowIds);
  let single: string | undefined;
  let parts: string[] | undefined;
  let answer: AcpmuxRow | undefined;
  for (let index = 0; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (row.kind === "user") answer = undefined;
    if (row.kind === "assistant") answer = row;
    const isSelected = selected ? selected.has(row.id) : row.id === singleId;
    if (isSelected) {
      const answerSelected = answer ? (selected ? selected.has(answer.id) : answer.id === singleId) : false;
      const repeatsAnswer = row.kind === "turnSummary" && answerSelected && row.text === answer!.text;
      if (!repeatsAnswer) {
        const text = transcriptCopyText(row);
        if (text) {
          if (single === undefined) {
            single = text;
          } else if (parts === undefined) {
            parts = [single, text];
          } else {
            parts.push(text);
          }
        }
      }
    }
    if (row.kind === "turnSummary") answer = undefined;
  }
  return parts ? parts.join("\n\n") : (single ?? "");
}
