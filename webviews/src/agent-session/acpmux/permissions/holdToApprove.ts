// Hold to approve (holdToApprove.experiment.ts): which asks need the hold, how long it lasts and how
// far its ring has filled. Pure, so the cards (PermissionCard.tsx, permissions/Panel.tsx) and the
// test read the same rules; the hold's pointer and key wiring is HoldButton.tsx.
import { experimentArm } from "../../../experiments/experiment";
import { HOLD_DURATIONS_MS, holdToApprove, holdToApproveDuration, type HoldScope } from "./holdToApprove.experiment";

/// What a card knows of one ask: its ACP tool kind and, for a shell call, its command.
export type HoldAsk = { kind?: string; command?: string };

/// Where a program name stands as the command run, not an argument: the line's start, after `;`, `&`,
/// `|`, `(` or a backquote, or after sudo, xargs or env.
const AT = String.raw`(?:^|[;&|(\x60]\s*|\b(?:sudo|xargs|env)\s+(?:-\S+\s+)*)`;
const run = (body: string) => new RegExp(AT + body);
/// Words of a shell command that delete, overwrite or rewrite what cannot be had back. A heuristic for
/// an experiment's scope, not a guard: a miss means an ask allows at once, as it does today.
const UNIX_DESTRUCTIVE = run(
  String.raw`(?:(?:rm|rmdir|unlink|shred|truncate|mkfs(?:\.\w+)?|sudo|kill|killall|pkill)(?:\s|$)|dd\s[^;&|]*\bof=|find\s[^;&|]*\s-delete\b|(?:chmod|chown)\s+(?:-\S*R\S*|--recursive)\b)`,
);
const GIT_DESTRUCTIVE =
  /\bgit\s+(?:reset\s+[^;&|]*--hard\b|clean\b|push\b[^;&|]*\s(?:(?:--force(?:-with-lease)?|-f)(?:\s|=|$)|\+\S)|restore\b|checkout\s+(?:[^;&|]*\s)?(?:--|\.)(?:\s|$)|branch\s+[^;&|]*-D\b|stash\s+(?:drop|clear)\b)/;
const SQL_DESTRUCTIVE = /\b(?:drop\s+(?:table|database|schema)|truncate\s+table|delete\s+from)\b/i;
// An output redirect that replaces a file (`> out.txt`), not an append, a descriptor dup or /dev/null.
const REDIRECT_DESTRUCTIVE = /(?:^|[^>&0-9])>(?![>&])\s*(?!\/dev\/null\b)[^\s;&|]/;

/// Whether an ask can lose work: a delete or move of files, or a shell command DESTRUCTIVE_COMMANDS
/// matches.
export function isDestructiveAsk(ask: HoldAsk): boolean {
  if (ask.kind === "delete" || ask.kind === "move") return true;
  const raw = ask.command;
  if (!raw) return false;
  const len = raw.length;
  const first = raw.charCodeAt(0);
  const last = raw.charCodeAt(len - 1);
  const command = first > 32 && first < 127 && last > 32 && last < 127 ? raw : raw.trim();
  if (!command) return false;
  if (command.indexOf(">") !== -1 && REDIRECT_DESTRUCTIVE.test(command)) return true;
  if (command.indexOf("git") !== -1 && GIT_DESTRUCTIVE.test(command)) return true;
  if (UNIX_DESTRUCTIVE.test(command)) return true;
  return SQL_DESTRUCTIVE.test(command);
}

/// Whether an allow of these asks needs the hold under `scope`: none when off, every ask under
/// `all`, and under `destructive` a group with any destructive ask.
export function holdApplies(scope: HoldScope, asks: readonly HoldAsk[]): boolean {
  if (scope === "off") return false;
  if (scope === "all") return true;
  for (let i = 0; i < asks.length; i += 1) {
    if (isDestructiveAsk(asks[i]!)) return true;
  }
  return false;
}

/// The hold's settings as the experiments give them now (the host override, the debug key, else
/// off and 600 ms).
export function holdSettings(): { scope: HoldScope; durationMs: number } {
  return {
    scope: experimentArm(holdToApprove),
    durationMs: HOLD_DURATIONS_MS[experimentArm(holdToApproveDuration)],
  };
}

/// Under Reduce Motion the ring moves in this many steps instead of sweeping.
export const REDUCED_STEPS = 4;

/// How far the ring has filled, 0 to 1, `elapsed` ms into a hold of `durationMs`. With reduced
/// motion it jumps a quarter at a time (still full exactly at the end), so it shows progress with no
/// sweep.
export function holdProgress(elapsed: number, durationMs: number, reduced = false): number {
  if (!(durationMs > 0)) return 1;
  const fraction = Math.min(1, Math.max(0, elapsed / durationMs));
  if (!reduced || fraction >= 1) return fraction;
  return Math.floor(fraction * REDUCED_STEPS) / REDUCED_STEPS;
}
