// Extension context chips (`cmux.composer.chip/1`) in a row over the composer\x27s prompt. The daemon
// decides which there are (cmux-tui-core apps/composer.rs `chips`, in `apps.composer.list` through
// the page host\x27s `cmux.apps.panels.composer`); this file only reads its answer, which lists again
// when the installed apps change, so a save of a local extension\x27s manifest redraws the row.
import { useComposerContribution } from "./extensionCommands";
import type { PageClient } from "../../../pages/shared/pageClient";

/// One chip, as the daemon answers it: a click writes `insert` into the draft.
export type ExtensionChip = {
  app: string;
  extension: string;
  id: string;
  label: string;
  detail?: string;
  insert: string;
};

const NONE: readonly ExtensionChip[] = [];
const NON_ASCII_WS = /^\s$/;

function isWhitespaceCode(code: number): boolean {
  if (code === 32 || (code >= 9 && code <= 13)) return true;
  if (code < 128) return false;
  return NON_ASCII_WS.test(String.fromCharCode(code));
}

/// The chips in an `apps.composer.list` reply; an entry with no id, label or insert text is dropped,
/// as is a second one of the same app and id.
export function extensionChipsFrom(reply: unknown): ExtensionChip[] {
  const chips = (reply as { chips?: unknown } | null)?.chips;
  if (!Array.isArray(chips) || chips.length === 0) return [];
  const out: ExtensionChip[] = [];
  let seen: Set<string> | undefined;
  for (let i = 0; i < chips.length; i += 1) {
    const entry = chips[i];
    if (!entry || typeof entry !== "object") continue;
    const raw = entry as Record<string, unknown>;
    const id = raw.id;
    const label = raw.label;
    const insert = raw.insert;
    if (typeof id !== "string" || !id || typeof label !== "string" || !label) continue;
    if (typeof insert !== "string" || !insert) continue;
    const appId = typeof raw.app === "string" ? raw.app : "";
    const outLen = out.length;
    if (seen) {
      const key = `${appId}\u0000${id}`;
      if (seen.has(key)) continue;
      seen.add(key);
    } else if (outLen > 0) {
      let duplicate = false;
      for (let j = 0; j < outLen; j += 1) {
        const prev = out[j]!;
        if (prev.id === id && prev.app === appId) {
          duplicate = true;
          break;
        }
      }
      if (duplicate) continue;
      if (outLen >= 4) {
        seen = new Set<string>();
        for (let j = 0; j < outLen; j += 1) {
          const prev = out[j]!;
          seen.add(`${prev.app}\u0000${prev.id}`);
        }
        seen.add(`${appId}\u0000${id}`);
      }
    }
    const chip: ExtensionChip = {
      app: appId,
      extension: typeof raw.extension === "string" ? raw.extension : "",
      id,
      label,
      insert,
    };
    const detail = raw.detail;
    if (typeof detail === "string" && detail.length > 0) chip.detail = detail;
    out.push(chip);
  }
  return out;
}

/// `text` with `insert` written at `caret`, set off from the words around it by one space each
/// side; the caret lands after it.
export function withChipText(text: string, caret: number, insert: string): { text: string; caret: number } {
  const len = text.length;
  const at = caret <= 0 ? 0 : caret >= len ? len : caret;
  const lead = at > 0 && !isWhitespaceCode(text.charCodeAt(at - 1)) ? " " : "";
  const trail = at < len && !isWhitespaceCode(text.charCodeAt(at)) ? " " : "";
  const nextCaret = at + lead.length + insert.length + trail.length;
  if (len === 0) return { text: insert, caret: nextCaret };
  if (at === 0) return { text: insert + trail + text, caret: nextCaret };
  if (at === len) return { text: text + lead + insert, caret: nextCaret };
  return { text: text.slice(0, at) + lead + insert + trail + text.slice(at), caret: nextCaret };
}

export function useExtensionChips(injectedClient?: PageClient | null): readonly ExtensionChip[] {
  return useComposerContribution<readonly ExtensionChip[]>(extensionChipsFrom, NONE, injectedClient);
}
