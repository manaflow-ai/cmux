import { useSyncExternalStore } from "react";

export const ACCOUNT_LABELS_KEY = "cmux.accountLabels.v1";
const ACCOUNT_LABELS_EVENT = "cmux:account-labels";
export const ACCOUNT_EMAILS_KEY = "cmux.accountEmails.v1";
const ACCOUNT_EMAILS_EVENT = "cmux:account-emails";
const MAX_LABEL_LENGTH = 128;

const EMPTY_LABELS: Record<string, string> = Object.freeze({});
let cachedRaw: string | null | undefined;
let cachedSnapshot: Record<string, string> = EMPTY_LABELS;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
let dispatchingLabels = false;

const EMPTY_EMAILS: Record<string, string> = Object.freeze({});
let cachedEmailsRaw: string | null | undefined;
let cachedEmailsSnapshot: Record<string, string> = EMPTY_EMAILS;
const emailListeners = new Set<() => void>();
let emailListenersSnapshot: (() => void)[] | null = null;

function hasOwnKeys(record: Record<string, string>): boolean {
  for (const key in record) {
    if (Object.hasOwn(record, key)) return true;
  }
  return false;
}
let dispatchingEmails = false;

const GENERIC_ACCOUNT_LABELS = new Set([
  "cli login",
  "codex cli login",
  "codex login",
  "chatgpt (codex cli login)",
  "chatgpt (cli login)",
  "codex (cli login)",
  "claude code login",
  "claude code (cli login)",
  "claude (cli login)",
  "claude login",
  "claude code",
  "claude",
  "codex",
  "chatgpt",
  "chatgpt plan",
  "chatgpt subscription",
  "claude subscription",
  "antigravity",
  "gemini",
  "gemini cli",
  "grok",
  "grok build",
  "supergrok",
  "cursor",
  "github",
  "github cli",
  "github cli login",
  "github copilot",
  "kimi code",
  "opencode",
  "opencode cli",
  "opencode cli login",
  "local login",
  "default",
  "account",
]);

const AUTO_NUMBERED_ACCOUNT_LABEL =
  /^(?:claude(?:\s+code)?|codex|chatgpt|antigravity|gemini(?:\s+cli)?|grok(?:\s+build)?|opencode|copilot|kimi(?:\s+code)?|cursor)(?:[\s_-]+#?\d+)$/i;

const GENERIC_LOGIN_LABEL =
  /^(?:chatgpt|codex|claude(?:\s+code)?|antigravity|gemini(?:\s+cli)?|grok(?:\s+build)?|supergrok|opencode|copilot|github(?:\s+copilot|\s+cli)?|kimi(?:\s+code)?|cursor|muse(?:\s+code)?)(?:\s+(?:subscription|plan|login|account|cli|cli\s+login|code\s+login|local\s+login))?(?:\s*\([^)]*\))?$/i;

const GENERIC_CLI_PHRASE = /\b(?:cli\s+login|code\s+login|local\s+login)\b/i;

function readStorageKey(storageKey: string): string | null | undefined {
  try {
    if (typeof window === "undefined" || !window.localStorage) return undefined;
    return window.localStorage.getItem(storageKey);
  } catch {
    return undefined;
  }
}

function parseMap(raw: string | null | undefined, empty: Record<string, string>): Record<string, string> {
  if (!raw) return empty;
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return empty;
    const clean: Record<string, string> = {};
    let hasEntries = false;
    const record = parsed as Record<string, unknown>;
    for (const key in record) {
      if (!Object.prototype.hasOwnProperty.call(record, key) || key === "__proto__") continue;
      const value = record[key];
      if (typeof value !== "string") continue;
      const trimmed = value.trim().slice(0, MAX_LABEL_LENGTH);
      if (!trimmed) continue;
      clean[key] = trimmed;
      hasEntries = true;
    }
    return hasEntries ? Object.freeze(clean) : empty;
  } catch {
    return empty;
  }
}

function notify() {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snap = listenersSnapshot;
  for (let i = 0; i < snap.length; i += 1) snap[i]!();
}

function notifyEmails() {
  const size = emailListeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of emailListeners) {
      listener();
      return;
    }
  }
  if (emailListenersSnapshot === null) emailListenersSnapshot = Array.from(emailListeners);
  const snap = emailListenersSnapshot;
  for (let i = 0; i < snap.length; i += 1) snap[i]!();
}

export function getAccountLabels(): Record<string, string> {
  const raw = readStorageKey(ACCOUNT_LABELS_KEY);
  if (raw === undefined) return cachedSnapshot;
  if (raw !== cachedRaw) {
    cachedRaw = raw;
    cachedSnapshot = parseMap(raw, EMPTY_LABELS);
  }
  return cachedSnapshot;
}

export function setAccountLabel(id: string, label: string | null): void {
  const key = id.trim();
  if (!key) return;
  const trimmed = label?.trim().slice(0, MAX_LABEL_LENGTH) ?? "";
  const current = getAccountLabels();
  const hasOwn = Object.prototype.hasOwnProperty.call(current, key);
  if (trimmed) {
    if (hasOwn && current[key] === trimmed) return;
  } else if (!hasOwn) {
    return;
  }
  const next: Record<string, string> = { ...current };
  if (trimmed) next[key] = trimmed;
  else delete next[key];
  const frozen = hasOwnKeys(next) ? Object.freeze(next) : EMPTY_LABELS;
  const serialized = frozen === EMPTY_LABELS ? null : JSON.stringify(frozen);
  cachedSnapshot = frozen;
  cachedRaw = serialized;
  try {
    if (typeof window !== "undefined" && window.localStorage) {
      if (serialized === null) {
        if (window.localStorage.getItem(ACCOUNT_LABELS_KEY) !== null)
          window.localStorage.removeItem(ACCOUNT_LABELS_KEY);
      } else if (window.localStorage.getItem(ACCOUNT_LABELS_KEY) !== serialized)
        window.localStorage.setItem(ACCOUNT_LABELS_KEY, serialized);
    }
  } catch {
    // Keep the in-memory snapshot when storage is restricted.
  }
  notify();
  if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") {
    dispatchingLabels = true;
    try {
      window.dispatchEvent(new Event(ACCOUNT_LABELS_EVENT));
    } catch {
      // Ignore synthetic environments without Event support.
    } finally {
      dispatchingLabels = false;
    }
  }
}

export function getAccountEmails(): Record<string, string> {
  const raw = readStorageKey(ACCOUNT_EMAILS_KEY);
  if (raw === undefined) return cachedEmailsSnapshot;
  if (raw !== cachedEmailsRaw) {
    cachedEmailsRaw = raw;
    cachedEmailsSnapshot = parseMap(raw, EMPTY_EMAILS);
  }
  return cachedEmailsSnapshot;
}

/** Shares discovered account emails (from Settings / daemon reads) across webviews so the model picker
 * can default labels to the account's email address instead of "CLI login". */
export function rememberAccountEmails(entries: Readonly<Record<string, string | null | undefined>>): void {
  const current = getAccountEmails();
  let next: Record<string, string> | undefined;
  for (const rawKey in entries) {
    if (!Object.prototype.hasOwnProperty.call(entries, rawKey)) continue;
    const key = rawKey.trim();
    if (!key || key === "__proto__") continue;
    const rawEmail = entries[rawKey];
    const email = rawEmail?.trim().slice(0, MAX_LABEL_LENGTH) ?? "";
    const target = next ?? current;
    const hasOwn = Object.prototype.hasOwnProperty.call(target, key);
    if (email) {
      if (!hasOwn || target[key] !== email) {
        if (!next) next = { ...current };
        next[key] = email;
      }
    } else if (rawEmail === null && hasOwn) {
      if (!next) next = { ...current };
      delete next[key];
    }
  }
  if (!next) return;
  const frozen = hasOwnKeys(next) ? Object.freeze(next) : EMPTY_EMAILS;
  const serialized = frozen === EMPTY_EMAILS ? null : JSON.stringify(frozen);
  cachedEmailsSnapshot = frozen;
  cachedEmailsRaw = serialized;
  try {
    if (typeof window !== "undefined" && window.localStorage) {
      if (serialized === null) {
        if (window.localStorage.getItem(ACCOUNT_EMAILS_KEY) !== null)
          window.localStorage.removeItem(ACCOUNT_EMAILS_KEY);
      } else if (window.localStorage.getItem(ACCOUNT_EMAILS_KEY) !== serialized)
        window.localStorage.setItem(ACCOUNT_EMAILS_KEY, serialized);
    }
  } catch {
    // Keep the in-memory snapshot when storage is restricted.
  }
  notifyEmails();
  if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") {
    dispatchingEmails = true;
    try {
      window.dispatchEvent(new Event(ACCOUNT_EMAILS_EVENT));
    } catch {
      // Ignore synthetic environments without Event support.
    } finally {
      dispatchingEmails = false;
    }
  }
}

let labelsWindow: Window | null = null;
const onLabelsStorage = (event: StorageEvent) => {
  if (event.key !== null && event.key !== ACCOUNT_LABELS_KEY) return;
  notify();
};
const onLabelsLocalEvent = () => {
  if (dispatchingLabels) return;
  notify();
};

function subscribeAccountLabels(onStoreChange: () => void): () => void {
  listeners.add(onStoreChange);
  listenersSnapshot = null;
  if (!labelsWindow && typeof window !== "undefined") {
    labelsWindow = window;
    labelsWindow.addEventListener("storage", onLabelsStorage);
    labelsWindow.addEventListener(ACCOUNT_LABELS_EVENT, onLabelsLocalEvent);
  }
  return () => {
    if (listeners.delete(onStoreChange)) listenersSnapshot = null;
    if (listeners.size === 0 && labelsWindow) {
      labelsWindow.removeEventListener("storage", onLabelsStorage);
      labelsWindow.removeEventListener(ACCOUNT_LABELS_EVENT, onLabelsLocalEvent);
      labelsWindow = null;
    }
  };
}

let emailsWindow: Window | null = null;
const onEmailsStorage = (event: StorageEvent) => {
  if (event.key !== null && event.key !== ACCOUNT_EMAILS_KEY) return;
  notifyEmails();
};
const onEmailsLocalEvent = () => {
  if (dispatchingEmails) return;
  notifyEmails();
};

function subscribeAccountEmails(onStoreChange: () => void): () => void {
  emailListeners.add(onStoreChange);
  emailListenersSnapshot = null;
  if (!emailsWindow && typeof window !== "undefined") {
    emailsWindow = window;
    emailsWindow.addEventListener("storage", onEmailsStorage);
    emailsWindow.addEventListener(ACCOUNT_EMAILS_EVENT, onEmailsLocalEvent);
  }
  return () => {
    if (emailListeners.delete(onStoreChange)) emailListenersSnapshot = null;
    if (emailListeners.size === 0 && emailsWindow) {
      emailsWindow.removeEventListener("storage", onEmailsStorage);
      emailsWindow.removeEventListener(ACCOUNT_EMAILS_EVENT, onEmailsLocalEvent);
      emailsWindow = null;
    }
  };
}

export function useAccountLabels(): Record<string, string> {
  return useSyncExternalStore(subscribeAccountLabels, getAccountLabels, () => EMPTY_LABELS);
}

export function useAccountEmails(): Record<string, string> {
  return useSyncExternalStore(subscribeAccountEmails, getAccountEmails, () => EMPTY_EMAILS);
}

/** Whether `label` is an un-customized generic/default account name (so an email address should take its place). */
export function isGenericAccountLabel(label: string | null | undefined, id?: string): boolean {
  const trimmed = label?.trim() ?? "";
  if (!trimmed) return true;
  const lower = trimmed.toLowerCase();
  if (id && lower === id.trim().toLowerCase()) return true;
  if (GENERIC_ACCOUNT_LABELS.has(lower)) return true;
  if (AUTO_NUMBERED_ACCOUNT_LABEL.test(trimmed)) return true;
  if (GENERIC_CLI_PHRASE.test(trimmed)) return true;
  return GENERIC_LOGIN_LABEL.test(trimmed);
}

/** Default account label before custom overrides: prefers the account's email address when `rawLabel` is generic. */
export function defaultAccountLabel(id: string, rawLabel: string, email?: string | null): string {
  const cleanEmail = email?.trim();
  if (cleanEmail && isGenericAccountLabel(rawLabel, id)) return cleanEmail;
  return rawLabel;
}

/** A stack account's default name: its email; with none, "Account N" in place of a CLI's own name
 * ("Grok Build"), which says nothing about whose account it is. `numbered` formats N. */
export function stackAccountLabel(
  id: string,
  rawLabel: string,
  email: string | null | undefined,
  number: number | undefined,
  numbered: (n: number) => string,
): string {
  if (!email?.trim() && number && isGenericAccountLabel(rawLabel, id)) return numbered(number);
  return defaultAccountLabel(id, rawLabel, email);
}

export function resolveAccountLabel(id: string, fallback: string, labels: Record<string, string>): string {
  const custom = labels[id]?.trim();
  return custom || fallback;
}

/** Maps a harness account family to its built-in or native connection id in Settings > Models. */
export function builtinConnectionIdForFamily(family: string | undefined): string | undefined {
  switch (family) {
    case "claude":
      return "claude-login";
    case "codex":
      return "codex-login";
    case "antigravity":
      return "antigravity-login";
    case "gemini":
      return "gemini-login";
    case "grok":
      return "grok-native-login";
    case "cursor":
      return "cursor-native-login";
    default:
      return undefined;
  }
}
