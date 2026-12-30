// Saved prompts: a message saved under a name (its name typed in the composer), offered in
// the composer's `/` menu next to the chat's commands. Picking one writes its text in place of the
// `/word`, its variables filled in. acpmux keeps them (`_acpmux/prompts_list`, `_acpmux/prompts_save`,
// `_acpmux/prompts_delete`, crates/acpmux/src/prompts.rs) beside the prompts cmux-next.json names
// under `agentPane.savedPrompts`, so every chat and pane on the machine lists the same ones. The pane
// keeps one copy for the page: read when the `/` menu opens (once per opening, never per key) and
// after each save, so a prompt saved in another chat shows the next time the menu opens here.
import { useSyncExternalStore } from "react";
import { sameValue } from "./session-info/sameValue";
import { intl } from "../../ui/intl";
import type { SlashCommand } from "./slashCommands";

export type SavedPrompt = {
  name: string;
  text: string;
  /// `settings`: from cmux-next.json, read-only here.
  source: "saved" | "settings";
  updatedAt?: number;
};

/// How the store reaches acpmux: the pane's client (App.tsx), absent in a page without one.
export type SavedPromptsTransport = {
  list(): Promise<unknown>;
  save(name: string, text: string): Promise<unknown>;
  remove(name: string): Promise<unknown>;
};

/// The longest name acpmux takes (prompts.rs).
export const PROMPT_NAME_MAX = 64;

let transport: SavedPromptsTransport | undefined;
let prompts: readonly SavedPrompt[] = [];
/// The read in flight, so a menu opened twice in a row asks once.
let reading: Promise<void> | undefined;
const listeners = new Set<() => void>();
const emit = () => {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  for (const listener of listeners) listener();
};

/// The rows of a `_acpmux/prompts_list` answer (or one save's `prompt`), the malformed ones left out.
export function promptsFrom(value: unknown): SavedPrompt[] {
  const list =
    value && typeof value === "object" && "prompts" in value ? (value as { prompts: unknown }).prompts : value;
  if (!Array.isArray(list)) return [];
  const rows: SavedPrompt[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const entry = list[i];
    if (!entry || typeof entry !== "object") continue;
    const { name, text, source, updatedAt } = entry as Record<string, unknown>;
    if (typeof name !== "string" || !name.trim() || typeof text !== "string" || !text.trim()) continue;
    const row: SavedPrompt = {
      name: name.trim(),
      text,
      source: source === "settings" ? "settings" : "saved",
    };
    if (typeof updatedAt === "number") row.updatedAt = updatedAt;
    rows.push(row);
  }
  return rows;
}

/// The pane's acpmux connection, or none. A page without one (a gallery, a test) keeps saves in the page.
/// Another connection (a reconnect, another machine's acpmux) starts from no list: the old one's
/// prompts are never shown or inserted, and its answers still on their way are dropped.
export function setSavedPromptsTransport(next: SavedPromptsTransport | undefined): void {
  if (next === transport) return;
  transport = next;
  reading = undefined;
  if (prompts.length) {
    prompts = [];
    emit();
  }
  if (next) void refreshSavedPrompts();
}

/// Saves and deletes begun or ended: a list read while one was out may not hold it.
let changes = 0;

/// Reads the list again from acpmux; the copy shown stays until the answer comes, and stays on a refusal.
/// An answer read while a save or delete was out is dropped and the list read again, so it never
/// takes back a save the page already shows.
export function refreshSavedPrompts(): Promise<void> {
  const via = transport;
  if (!via) return Promise.resolve();
  if (reading) return reading;
  const at = changes;
  let stale = false;
  const read = via.list().then(
    (reply) => {
      if (via !== transport) return;
      if (at !== changes) return void (stale = true);
      const next = promptsFrom(reply);
      if (sameValue(prompts, next)) return;
      prompts = next;
      emit();
    },
    () => undefined,
  );
  const settled = read.finally(() => {
    if (reading === settled) reading = undefined;
  });
  reading = settled;
  return settled.then(() => (stale && via === transport ? refreshSavedPrompts() : undefined));
}

const sameName = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

/// A save or delete asked before acpmux is connected: nothing was kept, so the page says it failed
/// (a copy held only in memory would be gone when the connection's list arrives).
export class SavedPromptsUnavailable extends Error {
  constructor() {
    super("acpmux is not connected yet");
    this.name = "SavedPromptsUnavailable";
  }
}

/// Saves `text` under `name`, replacing a saved prompt of that name. Rejects with acpmux's reason,
/// or [`SavedPromptsUnavailable`] before acpmux is connected.
export async function savePrompt(name: string, text: string): Promise<void> {
  const via = transport;
  if (!via) throw new SavedPromptsUnavailable();
  const trimmed = name.trim();
  const row: SavedPrompt = { name: trimmed, text, source: "saved", updatedAt: Date.now() };
  changes += 1;
  try {
    const reply = await via.save(trimmed, text);
    const saved = promptsFrom([(reply as { prompt?: unknown } | undefined)?.prompt])[0] ?? row;
    if (via !== transport) return;
    prompts = withPrompt(prompts, saved);
  } finally {
    changes += 1;
  }
  emit();
}

/// Deletes the saved prompt `name`. Rejects with acpmux's reason (a cmux-next.json prompt is removed
/// there), or [`SavedPromptsUnavailable`] before acpmux is connected.
export async function deletePrompt(name: string): Promise<void> {
  const via = transport;
  if (!via) throw new SavedPromptsUnavailable();
  changes += 1;
  try {
    await via.remove(name);
  } finally {
    changes += 1;
  }
  if (via !== transport) return;
  const next: SavedPrompt[] = [];
  for (let i = 0; i < prompts.length; i += 1) {
    const prompt = prompts[i]!;
    if (!sameName(prompt.name, name)) next.push(prompt);
  }
  prompts = next;
  emit();
}

/// `list` with `row` in its name's place (a saved row replaces a settings one of the same name), by name.
export function withPrompt(list: readonly SavedPrompt[], row: SavedPrompt): SavedPrompt[] {
  const out: SavedPrompt[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const prompt = list[i]!;
    if (!sameName(prompt.name, row.name)) out.push(prompt);
  }
  out.push(row);
  if (out.length > 1) {
    const collator = intl.Collator(undefined, { sensitivity: "base" });
    out.sort((a, b) => collator.compare(a.name, b.name));
  }
  return out;
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
const snapshot = () => prompts;
const emptyPrompts: readonly SavedPrompt[] = [];
const emptySnapshot = () => emptyPrompts;
const NOOP = () => {};
const noSubscription = () => NOOP;
/// The list as the page holds it now (outside render).
export const savedPromptsNow = (): readonly SavedPrompt[] => prompts;
export function useSavedPrompts(menuOpen: boolean): readonly SavedPrompt[] {
  const read = menuOpen ? snapshot : emptySnapshot;
  return useSyncExternalStore(menuOpen ? subscribe : noSubscription, read, read);
}
/// Tests and galleries: the list as if acpmux had answered it.
export function seedSavedPrompts(next: readonly SavedPrompt[]): void {
  prompts = next.slice();
  emit();
}

/// A name as the `/` word types it: lower case, words joined by `-` (`Review PR` is `/review-pr`).
const SLUG_NON_WORD_RE = /[^\p{L}\p{N}_.]+/gu;
const SLUG_EDGE_DASH_RE = /^-+|-+$/g;

export function promptSlug(name: string): string {
  return name.trim().toLowerCase().replace(SLUG_NON_WORD_RE, "-").replace(SLUG_EDGE_DASH_RE, "");
}

/// The `/` menu's rows for the saved prompts: `source: "saved"`, the slug as the name, the first
/// line as the description, the text as `body`. A slug two prompts share goes to the first.
export function savedPromptCommands(list: readonly SavedPrompt[]): SlashCommand[] {
  const seen = new Set<string>();
  const commands: SlashCommand[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const prompt = list[i]!;
    const name = promptSlug(prompt.name);
    if (!name || seen.has(name)) continue;
    seen.add(name);
    commands.push({ name, description: firstLine(prompt.text), source: "saved", body: prompt.text });
  }
  return commands;
}

const LEADING_SLASH_CMD_RE = /^\/\S+\s*/;
const PROMPT_MARKDOWN_RE = /[`*_#>[\]]/g;
const WORD_RE = /\S+/g;
const WORD_TAIL_RE = /\S*/y;
const TRAILING_SLASH_RE = /\/+$/;

const firstLine = (text: string) => {
  const trimmed = text.trim();
  const nl = trimmed.indexOf("\n");
  return (nl < 0 ? trimmed : trimmed.slice(0, nl)).slice(0, 120);
};

/// A name to offer when saving `text`: its first words, at most five, cut to the name's limit.
export function suggestedName(text: string): string {
  const cleaned = firstLine(text.replace(LEADING_SLASH_CMD_RE, "")).replace(PROMPT_MARKDOWN_RE, "");
  WORD_RE.lastIndex = 0;
  let words = "";
  let count = 0;
  let match: RegExpExecArray | null;
  while (count < 5 && (match = WORD_RE.exec(cleaned)) !== null) {
    words = count === 0 ? match[0] : `${words} ${match[0]}`;
    count += 1;
  }
  WORD_RE.lastIndex = 0;
  return words.slice(0, PROMPT_NAME_MAX).trim();
}

/// What a prompt's variables are filled with: `{{date}}`, `{{time}}`, `{{folder}}`, `{{cwd}}` and
/// `{{branch}}` from the chat; any other name stays for the person to type over.
export type PromptContext = { cwd?: string; branch?: string; now?: Date };

const VARIABLE = /\{\{\s*([A-Za-z][\w-]*)\s*\}\}/g;

const pad = (value: number) => String(value).padStart(2, "0");

/// `text` with the variables the chat knows filled in, and the first one left (its range in the
/// result), which the composer selects so typing replaces it.
/// Where the word the caret at `at` sits in ends: a saved prompt picked from `/sta|ndup` replaces the
/// whole `/standup`, as a command's completion does.
export const wordEnd = (value: string, at: number): number => {
  WORD_TAIL_RE.lastIndex = at;
  return at + (WORD_TAIL_RE.exec(value)?.[0].length ?? 0);
};

export function fillPrompt(text: string, context: PromptContext): { text: string; open?: [number, number] } {
  if (!text.includes("{{")) return { text };
  VARIABLE.lastIndex = 0;
  let match = VARIABLE.exec(text);
  if (!match) return { text };
  const now = context.now ?? new Date();
  const trimmedCwd = context.cwd?.replace(TRAILING_SLASH_RE, "");
  const lastSlash = trimmedCwd ? trimmedCwd.lastIndexOf("/") : -1;
  const folder = (trimmedCwd ? (lastSlash < 0 ? trimmedCwd : trimmedCwd.slice(lastSlash + 1)) : "") || undefined;
  const known: Record<string, string | undefined> = {
    date: `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`,
    time: `${pad(now.getHours())}:${pad(now.getMinutes())}`,
    folder,
    cwd: context.cwd || undefined,
    branch: context.branch || undefined,
  };
  let open: [number, number] | undefined;
  let out = "";
  let last = 0;
  while (match !== null) {
    out += text.slice(last, match.index);
    last = match.index + match[0].length;
    const name = match[1]!.toLowerCase();
    // Own keys only: `{{constructor}}` is a variable left open, not Object's.
    const value = Object.hasOwn(known, name) ? known[name as keyof typeof known] : undefined;
    if (value !== undefined) out += value;
    else {
      if (!open) open = [out.length, out.length + match[0].length];
      out += match[0];
    }
    match = VARIABLE.exec(text);
  }
  VARIABLE.lastIndex = 0;
  out += text.slice(last);
  return open ? { text: out, open } : { text: out };
}
