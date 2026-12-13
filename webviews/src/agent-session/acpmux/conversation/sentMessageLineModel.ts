import { SubsessionStore } from "../subagents/subsessions";
import { useSyncExternalStore } from "react";
import { senderLabel } from "./incomingMessageCardModel";
import { subscribeDisclosure, notifyDisclosure } from "./disclosureStore";
import type { SentEntry } from "./toolGroups";
import { sentPageMatches } from "./sentPageMatches";

/// Rendering page size for an opened sent-message group.
export const SEND_PAGE_SIZE = 32;

export function sentPageBounds(total: number, page: number) {
  const lastPage = Math.max(0, Math.ceil(total / SEND_PAGE_SIZE) - 1);
  const current = Math.min(Math.max(0, page), lastPage);
  const start = current * SEND_PAGE_SIZE;
  return { current, lastPage, start, end: Math.min(start + SEND_PAGE_SIZE, total) };
}

export type SentPageFind = { needle: string; toolId?: string };

type SentPageState = {
  page: number;
  find?: SentPageFind;
};

const sentPages = new Map<string, SentPageState>();
const EMPTY_SENT_PAGE_STATE: SentPageState = { page: 0 };

const sentPageKey = (sessionId: string | undefined, disclosureKey: string): string =>
  `${sessionId ?? ""}\u0000${disclosureKey}`;

function sameFind(left: SentPageFind | undefined, right: SentPageFind | undefined): boolean {
  return left?.needle === right?.needle && left?.toolId === right?.toolId;
}

export function sentPageState(sessionId: string | undefined, disclosureKey: string): SentPageState {
  return sentPages.get(sentPageKey(sessionId, disclosureKey)) ?? EMPTY_SENT_PAGE_STATE;
}

export function sentPageStateSignature(sessionId: string | undefined, disclosureKey: string): string {
  const state = sentPageState(sessionId, disclosureKey);
  return `${state.page}|${state.find?.needle ?? ""}|${state.find?.toolId ?? ""}`;
}

function updateSentPage(
  sessionId: string | undefined,
  disclosureKey: string,
  rowId: string | undefined,
  next: SentPageState,
): void {
  const key = sentPageKey(sessionId, disclosureKey);
  const current = sentPages.get(key) ?? EMPTY_SENT_PAGE_STATE;
  if (current.page === next.page && sameFind(current.find, next.find)) return;
  if (next.page === 0 && next.find === undefined) sentPages.delete(key);
  else sentPages.set(key, { page: next.page, find: next.find });
  notifyDisclosure(sessionId, rowId === undefined ? undefined : [rowId]);
}

export function setSentPage(
  sessionId: string | undefined,
  disclosureKey: string,
  rowId: string | undefined,
  page: number,
): void {
  updateSentPage(sessionId, disclosureKey, rowId, { ...sentPageState(sessionId, disclosureKey), page });
}

export function setSentPageFind(
  sessionId: string | undefined,
  disclosureKey: string,
  rowId: string | undefined,
  find: SentPageFind | undefined,
): void {
  updateSentPage(sessionId, disclosureKey, rowId, { ...sentPageState(sessionId, disclosureKey), find });
}

export type SentPageView = {
  current: number;
  lastPage: number;
  start: number;
  end: number;
  mounted: readonly number[];
  matches: readonly number[];
  pager: boolean;
};

export function sentPageView(
  sessionId: string | undefined,
  disclosureKey: string,
  entries: readonly SentEntry[],
): SentPageView {
  const state = sentPageState(sessionId, disclosureKey);
  const matches = state.find ? sentPageMatches(entries, state.find) : [];
  if (matches.length > 0)
    return {
      current: 0,
      lastPage: 0,
      start: matches[0] ?? 0,
      end: (matches.at(-1) ?? 0) + 1,
      mounted: matches,
      matches,
      pager: false,
    };
  const bounds = sentPageBounds(entries.length, state.page);
  return {
    ...bounds,
    mounted: Array.from({ length: bounds.end - bounds.start }, (_, at) => bounds.start + at),
    matches,
    pager: entries.length > SEND_PAGE_SIZE,
  };
}

export function useSentPageSnapshot(sessionId: string | undefined, disclosureKey: string): string {
  return useSyncExternalStore(
    subscribeDisclosure,
    () => sentPageStateSignature(sessionId, disclosureKey),
    () => sentPageStateSignature(sessionId, disclosureKey),
  );
}

export function resetSentPageState(): void {
  if (sentPages.size === 0) return;
  sentPages.clear();
  notifyDisclosure();
}

/// How the line reads. `sentence`, the default: "Sent to tests", then the first line muted
/// (Leo 2026-10-24: "sending message or sent message to X or Y"). The others are gallery versions
/// kept beside it (SentMessageLine.gallery.ts): `arrow`, "→ tests: <first line>" (#24977's line),
/// and `quote`, "Sent to tests: “<first line>”". The native host sends no value.
export type SentLook = "sentence" | "arrow" | "quote";

const LOOKS: readonly SentLook[] = ["sentence", "arrow", "quote"];
export let look: SentLook = "sentence";
export const listeners = new Set<() => void>();

/// The theme carried a look: the transcript follows at once. Anything else keeps the default.
export function configureSentLook(value: unknown): void {
  const next = LOOKS.find((one) => one === value) ?? "sentence";
  if (next === look) return;
  look = next;
  for (const listener of listeners) listener();
}

/// The listed chat a send's target names: its id when the call gives it, else the chat with that
/// name, on that host for `host/name` or `host:name` (a basket such as `reports:leo` is no chat).
export function targetChat(store: SubsessionStore, target: string, sessionId?: string): string | undefined {
  if (sessionId) return store.has(sessionId) ? sessionId : undefined;
  // A peer's chat is listed as `host/name` (acpmux hub/peers.rs); a send may name a chat by its id.
  const listed = store.find(target);
  if (listed) return listed;
  if (store.has(target)) return target;
  const split = /^([^/:]+)[/:](.+)$/.exec(target);
  if (!split) return undefined;
  const id = store.find(`${split[1]}/${split[2]}`) ?? store.find(split[2]!);
  return id && (store.find(`${split[1]}/${split[2]}`) === id || store.host(id) === split[1]) ? id : undefined;
}

/// A message's disclosure and React key: the call's id, and for one message of a batch its place
/// in the batch, so each message of one call opens on its own.
export function sendKey(id: string, index?: number): string {
  return index === undefined ? id : `${id}#${index}`;
}

/// A recipient's name and the machine it runs on, as a received message's sender reads
/// (IncomingMessageCard.tsx `senderLabel`): `host/name` and `host:name` name a peer's chat, and the
/// listed chat's own machine names it otherwise. A basket (`reports:leo`) is no machine's.
export function recipientPlace(target: string, listedHost: string | undefined): { name: string; host?: string } {
  const split = /^([^/:\s]+)[/:](.+)$/.exec(target.trim());
  if (listedHost) {
    const name = senderLabel(split && split[1] === listedHost ? split[2]! : target, listedHost);
    return { name, host: listedHost };
  }
  if (split && target.includes("/")) return { name: split[2]!, host: split[1] };
  return { name: target };
}
