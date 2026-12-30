// Settings > Privacy and Security > Shared Links (design chat-multiplayer.md 2, "Shared links"): the
// rows the card draws from this Mac's daemon's shares (`cmux.settings.shares.list`). The daemon keeps
// ended shares for a while (revoked, expired, closed); the card lists only the ones that still let
// someone in, newest first, like ChatGPT's Settings > Data controls > Shared links.
import type { SharesState, ShareWire } from "./ops";
import { compareLocale } from "../../ui/compareLocale";
import { intl } from "../../ui/intl";

/** One shared chat's row. */
export type SharedLinkRow = {
  id: string;
  /** The chat's tab title; null when no tab shows the chat (the card says "Untitled chat"). */
  chat: string | null;
  /** `link`: a guest link only. `people`: cmux accounts are invited (`invited` of them). */
  kind: "link" | "people";
  invited: number;
  createdAt: number;
  expiresAt: number;
  /** The names of the guests in the chat now. */
  guests: string[];
};

const EMPTY_TITLES: Record<string, string> = {};
const SHARE_TIME_OPTS: Intl.DateTimeFormatOptions = { hour: "numeric", minute: "2-digit" };
const SHARE_DATE_OPTS: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" };

/** A share still lets someone in: it is live and has not run out. */
export function shareIsLive(share: ShareWire, now: number): boolean {
  return (share.state === "active" || share.state === "provisioning") && share.expires_at > now;
}

/** The card's rows: live shares, newest first (ties by id, so the order never flickers). */
export function sharedLinkRows(state: SharesState | null | undefined, now: number): SharedLinkRow[] {
  if (!state?.available || !state.shares?.length) return [];
  const titles = state.titles ?? EMPTY_TITLES;
  const rows: SharedLinkRow[] = [];
  for (let i = 0; i < state.shares.length; i += 1) {
    const share = state.shares[i]!;
    if (!shareIsLive(share, now)) continue;
    let invited = 0;
    if (share.invitees) {
      for (let j = 0; j < share.invitees.length; j += 1) {
        if (share.invitees[j]!.state === "invited") invited += 1;
      }
    }
    const guests: string[] = [];
    for (let j = 0; j < share.guests.length; j += 1) {
      const guest = share.guests[j]!;
      if (guest.state === "active") guests.push(guest.account ?? guest.name);
    }
    const title = titles[String(share.surface)]?.trim();
    rows.push({
      id: share.share_id,
      chat: title ? title : null,
      kind: invited > 0 ? "people" : "link",
      invited,
      createdAt: share.created_at,
      expiresAt: share.expires_at,
      guests,
    });
  }
  if (rows.length > 1) rows.sort((a, b) => b.createdAt - a.createdAt || compareLocale(a.id, b.id));
  return rows;
}

/** `next` with each row equal to the one `previous` had for its id replaced by that one, so a memo
 * row whose share did not change skips a new read of the list. */
export function keepUnchangedLinks(previous: readonly SharedLinkRow[], next: SharedLinkRow[]): SharedLinkRow[] {
  if (previous.length === 0 || next.length === 0) return next;
  const held = new Map<string, SharedLinkRow>();
  for (let i = 0; i < previous.length; i += 1) {
    const row = previous[i]!;
    held.set(row.id, row);
  }
  return next.map((row) => {
    const old = held.get(row.id);
    return old && sameLink(old, row) ? old : row;
  });
}

function sameLink(a: SharedLinkRow, b: SharedLinkRow): boolean {
  if (
    a.chat !== b.chat ||
    a.kind !== b.kind ||
    a.invited !== b.invited ||
    a.createdAt !== b.createdAt ||
    a.expiresAt !== b.expiresAt ||
    a.guests.length !== b.guests.length
  ) {
    return false;
  }
  for (let i = 0; i < a.guests.length; i += 1) {
    if (a.guests[i] !== b.guests[i]) return false;
  }
  return true;
}

/** The start of `now`'s day: all a row's dates need of the clock (shareDate only asks whether a
 * date is today), so the rows draw again once a day, not on every read of the clock. */
export function startOfDay(now: number): number {
  const day = new Date(now);
  day.setHours(0, 0, 0, 0);
  return day.getTime();
}

/** A row's date in the page's locale: the day, and the time when it is today. */
export function shareDate(at: number, now: number, locale: string): string {
  const date = new Date(at);
  const ref = new Date(now);
  const sameDay =
    ref.getFullYear() === date.getFullYear() && ref.getMonth() === date.getMonth() && ref.getDate() === date.getDate();
  const format = sameDay ? intl.DateTimeFormat(locale, SHARE_TIME_OPTS) : intl.DateTimeFormat(locale, SHARE_DATE_OPTS);
  return format.format(date);
}
