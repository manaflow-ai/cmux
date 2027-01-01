// A shell command in a few words, for a one-line note that has no room for all of it (a background
// task's end, BackgroundTaskNote.tsx): the step that does the work, without the setup before it.
// `export PATH="…"; B=~/x; cd repo && cmux browser open …` reads "cmux browser open …" (Leo
// 2026-10-20: "a short human label, not the raw command").
import { baseName, isAssignmentOnly, mainStep, withoutAssignments, withoutHeredocMarkers } from "./shellSteps";
import { sliceWhole } from "../../../ui/wholeChars";

const WS_COLLAPSE_RE = /\s+/g;
const UNICODE_WS_RE = /\s/;
const LINE_BREAK_RE = /[\r\n]+/g;

function needsWhitespaceCollapse(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code === 32) {
      if (text.charCodeAt(i + 1) === 32) return true;
    } else if ((code >= 9 && code <= 13) || code >= 128) {
      return true;
    }
  }
  return false;
}

/// A program named by its path reads as its name: `/opt/x/bin/cmux` is `cmux`.
function programName(step: string): string {
  if (step.length === 0) return step;
  const first = step.charCodeAt(0);
  if (first === 34 /* " */ || first === 39 /* ' */) {
    const close = step.indexOf(step[0]!, 1);
    if (close > 1) {
      const program = step.slice(1, close);
      const name = program.indexOf("/") >= 0 ? baseName(program) : program;
      return `${name}${step.slice(close + 1)}`;
    }
  }
  if (first <= 32 && (first === 32 || (first >= 9 && first <= 13))) return step;
  let end = 0;
  let slash = -1;
  while (end < step.length) {
    const code = step.charCodeAt(end);
    if (code === 32 || (code >= 9 && code <= 13)) break;
    if (code >= 128 && UNICODE_WS_RE.test(step[end]!)) break;
    if (code === 47 /* / */) slash = end;
    end += 1;
  }
  if (slash < 0) return step;
  return `${baseName(step.slice(0, end))}${step.slice(end)}`;
}

/// `command` in at most `max` characters: its first step that is not setup, its program by name,
/// an ellipsis where steps or words were left out. A transcript row passes no `max` (ROW_WIDTH): it
/// draws the whole step and CSS cuts it at the row's right edge (Leo, 2026-10-22: "shouldnt these
/// also ellipsis later"); a one-line note with no room keeps the cap.
export function shortCommand(command: string, max = 60): string {
  // The step that does the work (shellSteps.ts): setup and plumbing before it go, each word whole.
  const { step, more } = mainStep(command);
  if (!step) return "";
  // A step that is only assignments reads whole: its first word is no program to shorten.
  const bare = withoutHeredocMarkers(withoutAssignments(step));
  const raw = isAssignmentOnly(bare) ? bare : programName(bare);
  let text = needsWhitespaceCollapse(raw) ? raw.replace(WS_COLLAPSE_RE, " ") : raw;
  if (text.length > max) text = `${sliceWhole(text, max - 1).trimEnd()}…`;
  else if (more) text = `${text} …`;
  return text;
}

/// The command line shown as activity in a running tray row. Unlike `shortCommand`, this keeps
/// the command's actual shell text (including later steps such as `; echo t`) and only trims it to
/// the available single-line width.
export function trimRawCommand(command: string, max = 60): string {
  // Keep spaces inside quoted shell arguments intact; only flatten line breaks so the activity fits
  // one visual line without changing the command a person recognizes.
  const trimmed = command.trim();
  const text = trimmed.includes("\n") || trimmed.includes("\r") ? trimmed.replace(LINE_BREAK_RE, " ") : trimmed;
  if (text.length <= max) return text;
  return `${sliceWhole(text, Math.max(1, max - 1)).trimEnd()}…`;
}

/// No character cap: the row's CSS ellipsis cuts the line where the row ends.
export const ROW_WIDTH = Number.POSITIVE_INFINITY;
