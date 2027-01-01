import { type CSSProperties, type ReactNode } from "react";
import type { DiffEdit, TurnFile } from "../diff";
import { useT } from "../i18n";
import { LOADING_TEXT_LINES } from "./editDiffLoadingModel";
/// What the placeholder draws for one edit: its hunks' lines and, before a hunk that skips lines
/// of the file, the separator Pierre draws there (its `collapsedBefore`, @pierre/diffs
/// parsePatchFiles: the hunk's new-file start less the previous hunk's end, from the same ranges
/// `editPatch` writes). Pierre draws no separator after the last hunk of a patch.
type Part = { kind: "sep" } | { kind: "line"; text: string } | { kind: "rest"; lines: number };
const SEP_PART: Part = { kind: "sep" };

function lineDigits(maxLine: number): number {
  if (maxLine < 10_000) return 4;
  if (maxLine < 100_000) return 5;
  if (maxLine < 1_000_000) return 6;
  return String(maxLine).length;
}

function editParts(edit: DiffEdit, budget: number): { parts: Part[]; digits: number } {
  const parts: Part[] = [];
  let lastEnd = 0;
  let maxLine = 0;
  let drawn = 0;
  let rest = 0;
  for (let h = 0; h < edit.hunks.length; h += 1) {
    const lines = edit.hunks[h]!.lines;
    let firstNewLine: number | undefined;
    let firstOldLine: number | undefined;
    let newCount = 0;
    let sawNew = false;
    let sawOld = false;
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      if (line.type !== "del") {
        if (!sawNew) {
          sawNew = true;
          firstNewLine = line.newLine;
        }
        newCount += 1;
      }
      if (line.type !== "add" && !sawOld) {
        sawOld = true;
        firstOldLine = line.oldLine;
      }
    }
    const start = firstNewLine ?? Math.max(0, (firstOldLine ?? 1) - 1);
    if (start - 1 - lastEnd > 0) {
      if (rest) parts.push({ kind: "rest", lines: rest });
      rest = 0;
      parts.push(SEP_PART);
    }
    lastEnd = start + newCount - 1;
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      const nl = line.newLine ?? 0;
      const ol = line.oldLine ?? 0;
      if (nl > maxLine) maxLine = nl;
      if (ol > maxLine) maxLine = ol;
      if (drawn < budget) {
        parts.push({ kind: "line", text: line.text });
        drawn += 1;
      } else rest += 1;
    }
  }
  if (rest) parts.push({ kind: "rest", lines: rest });
  return { parts, digits: lineDigits(maxLine) };
}

/** No syntax renderer in this dependency graph. While Pierre's chunk loads, each edit draws its
 * lines as text in the diff's font, column and wrapping, painted as bars, so the body is as tall
 * as the rendered diff and nothing moves when it replaces this (gallery health's layout-shift
 * check). A cut preview draws its hidden lines too, so Show all opens it to the rendered diff's
 * height while the chunk is still pending. */
export function EditDiffLoading({ file, wrap }: { file: TurnFile; wrap: boolean }) {
  const t = useT();
  let budget = LOADING_TEXT_LINES;
  const editNodes: ReactNode[] = [];
  for (let index = 0; index < file.edits.length; index += 1) {
    const edit = file.edits[index]!;
    if (!edit.hunks.length) {
      editNodes.push(
        <div key={edit.toolId + index} className="cv-edit-diff__empty">
          {t("changes.noLineChanges")}
        </div>,
      );
      continue;
    }
    const { parts, digits } = editParts(edit, Math.max(0, budget));
    let linesUsed = 0;
    const children: ReactNode[] = [];
    for (let at = 0; at < parts.length; at += 1) {
      const part = parts[at]!;
      if (part.kind === "sep") {
        children.push(<div key={at} className="cv-edit-diff__loading-sep" />);
      } else if (part.kind === "rest") {
        children.push(
          <div
            key={at}
            className="cv-edit-diff__loading-rest"
            style={{ "--cv-loading-lines": part.lines } as CSSProperties}
          />,
        );
      } else {
        linesUsed += 1;
        children.push(
          <div key={at} className="cv-edit-diff__loading-line">
            {part.text ? <span>{part.text}</span> : null}
          </div>,
        );
      }
    }
    budget -= linesUsed;
    editNodes.push(
      <div
        key={edit.toolId + index}
        className="cv-edit-diff__loading-lines"
        data-numbered={edit.numbered}
        data-wrap={wrap}
        data-find-skip=""
        aria-hidden="true"
        style={{ "--cv-loading-digits": digits } as CSSProperties}
      >
        {children}
      </div>,
    );
  }
  return (
    <section className="cv-edit-diff__loading" aria-label={t("changes.loading")} aria-busy="true">
      {editNodes}
    </section>
  );
}
