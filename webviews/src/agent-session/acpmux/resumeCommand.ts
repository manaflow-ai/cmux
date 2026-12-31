// `/resume <ref>` (Lawrence 2026-11-07: "i paste in 920ab030-… and i want it to 'just work'"):
// the app finds the chat a pasted session id, id start, transcript path or resume command names
// (acpmux's `_acpmux/chat_resolve`) and resumes it in this chat's tab, in its own folder,
// with no further question. A bare `/resume` opens the chats search. Either way the chat takes the tab
// `/resume` was typed in, as in the harness's own terminal.
import { CmuxCommandRefused } from "./cmuxCommands";
import type { StringKey } from "./i18n";

/// The app's answer to `chats.resume`: `opened`, or why no chat opened.
export type ResumeStatus = "opened" | "notFound" | "ambiguous" | "tooShort" | "unavailable";

type CallNative = (method: string, params?: Record<string, unknown>) => Promise<unknown>;
type Translate = (key: StringKey, values?: Record<string, string | number>) => string;

/// The refusal the composer shows for each status but `opened`.
const REFUSALS: Record<Exclude<ResumeStatus, "opened">, StringKey> = {
  notFound: "composer.cmuxResumeNotFound",
  ambiguous: "composer.cmuxResumeAmbiguous",
  tooShort: "composer.cmuxResumeTooShort",
  unavailable: "composer.cmuxResumeUnavailable",
};

/// The `action.run` a bare `/resume` sends: the chats search. `sessionId` names the chat it was typed in,
/// whose tab the chat picked takes; absent (New Tab, Quick Chat), the app goes by the tab itself.
export function resumeSearch(sessionId: string | undefined): { id: string; session?: string } {
  return { id: "agentPane.searchChats", ...(sessionId && { session: sessionId }) };
}

/// Runs `/resume` with `args`: bare, the chats search (`searchToResume`); with a reference, the app's
/// `chats.resume`. Resolves once the chat opens; rejects with the inline refusal otherwise, so the
/// composer keeps the draft and says why.
export function runResume(
  args: string | undefined,
  callNative: CallNative,
  searchToResume: () => void,
  t: Translate,
): true | Promise<void> {
  const ref = args?.trim() ?? "";
  if (!ref) {
    searchToResume();
    return true;
  }
  return callNative("chats.resume", { ref }).then(
    (reply) => {
      const status = (reply as { status?: unknown } | null)?.status;
      if (status === "opened") return;
      const key = REFUSALS[status as keyof typeof REFUSALS] ?? REFUSALS.unavailable;
      throw new CmuxCommandRefused(t(key, { ref: shown(ref) }));
    },
    (error: unknown) => {
      if (error instanceof CmuxCommandRefused) throw error;
      throw new CmuxCommandRefused(t(REFUSALS.unavailable, { ref: shown(ref) }));
    },
  );
}

const SESSION_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const QUOTES = /^["'`<]+|["'`>]+$/g;
const NEWLINE_RE = /[\r\n]/;
const SLASH_RESUME_RE = /^\/resume\s+(.+)$/i;
const WS_SPLIT_RE = /\s+/;
const INLINE_RESUME_RE = /^--resume=(.+)$/;

function parseSessionId(word: string | undefined): string | undefined {
  const unquoted = word?.replace(QUOTES, "");
  return unquoted && SESSION_ID.test(unquoted) ? unquoted : undefined;
}

/// The chat New Tab's text names to resume (user 2026-11-20: "resuming claude sessions needs to
/// 'just work'"): `/resume <ref>` (any reference acpmux's `_acpmux/chat_resolve` reads), a pasted
/// session id alone, or the harness's own resume command (`claude --resume <id>`, `claude -r <id>`,
/// `codex resume <id>`, other flags anywhere). Undefined for anything else: a bare `/resume` (the
/// slash menu's row opens the chats search), prose that mentions an id, more than one line.
export function resumeReference(text: string): string | undefined {
  const trimmed = text.trim();
  if (!trimmed || NEWLINE_RE.test(trimmed)) return undefined;
  const slash = SLASH_RESUME_RE.exec(trimmed);
  if (slash) return slash[1]!.trim();
  const bare = trimmed.replace(QUOTES, "");
  if (SESSION_ID.test(bare)) return bare;
  const words = trimmed.split(WS_SPLIT_RE);
  const program = words[0]!.toLowerCase();
  if (program === "claude") {
    for (let at = 1; at < words.length; at += 1) {
      const word = words[at]!;
      const inline = INLINE_RESUME_RE.exec(word);
      if (inline) return parseSessionId(inline[1]);
      if (word === "--resume" || word === "-r") return parseSessionId(words[at + 1]);
    }
    return undefined;
  }
  if (program === "codex" && words[1] === "resume") {
    for (let at = 2; at < words.length; at += 1) {
      const found = parseSessionId(words[at]);
      if (found) return found;
    }
  }
  return undefined;
}

/// How the Resume row names its reference: a session id's first block, a path's file name.
export function shownResumeReference(ref: string): string {
  if (SESSION_ID.test(ref)) return `${ref.slice(0, 8)}…`;
  return shown(ref);
}

/// A long pasted path reads as its file name in the refusal.
function shown(ref: string): string {
  const slash = ref.lastIndexOf("/");
  const name = (slash < 0 ? ref : ref.slice(slash + 1)) || ref;
  return name.length > 48 ? `${name.slice(0, 47)}…` : name;
}
