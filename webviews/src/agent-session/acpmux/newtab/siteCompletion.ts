// Short-input address completion (Lawrence 2026-12-05: "gm" is gmail.com, "go" google.com, short
// text completes from history only). Below SHORT_INPUT_LENGTH characters the field completes a site
// only from the person's own visits, never from the built-in top sites, and only when one site
// clearly leads: an agent prompt that starts with "go" or "no" stays a prompt.
//
// The numbers come from a replay of a real browser history (plans/cmux-next/new-tab-prediction.md):
// 506 typed visits to named hosts, 549 typed-text picks, 171 searches and 59,107 first prompts of
// agent chats. With these rules no search or prompt got an address, and every one-letter pick did.

/// One site the person visited, as the host sends it (`newTab.omnibar.sites`): its host without
/// `www.`, the visits typed into an address field, all visits, and the last visit (ms since 1970).
export type OmnibarSite = { host: string; typed: number; visits: number; last: number };

/// Text shorter than this completes only from the person's history (the replay's best n: from 3
/// characters the top sites list adds 9 right picks for 5 wrong ones and no wrong submission).
export const SHORT_INPUT_LENGTH = 3;
/// A typed visit counts this many plain visits: typing an address is a stronger choice than a link.
export const TYPED_WEIGHT = 10;
/// A visit's weight halves every 30 days (7 and 90 days scored the same or worse in the replay).
export const HALF_LIFE_MS = 30 * 24 * 60 * 60 * 1000;
/// The leader needs more than this share of the matching sites' weight: no guess between two close sites.
export const LEAD_SHARE = 0.5;
/// The leader's least weight: a fresh visit. Three visits half a year ago complete nothing.
export const MIN_WEIGHT = 1;
/// Plain visits a site needs without a typed one: 5 for one character, 2 above.
const MIN_VISITS_ONE_CHAR = 5;
const MIN_VISITS = 2;

/// A site's weight `now`: typed visits count TYPED_WEIGHT times, everything halves per HALF_LIFE_MS.
export function siteWeight(site: OmnibarSite, now: number): number {
  const age = Math.max(0, now - site.last);
  return (TYPED_WEIGHT * site.typed + site.visits) * 0.5 ** (age / HALF_LIFE_MS);
}

/// The host `text` completes to from history, or undefined. Only lowercase text with no space: a
/// capital or a space starts a sentence (the replay's one wrong prompt was a capital "A"). A host
/// equal to the text needs no completion.
// perf-hot: 1ms new-tab-omnibar-keystroke
export function siteCompletion(text: string, sites: readonly OmnibarSite[], now: number): string | undefined {
  if (!text || text.length >= SHORT_INPUT_LENGTH || /\s/.test(text) || text !== text.toLowerCase()) return undefined;
  const minVisits = text.length === 1 ? MIN_VISITS_ONE_CHAR : MIN_VISITS;
  let best: string | undefined;
  let bestWeight = 0;
  let total = 0;
  for (const site of sites) {
    if (site.host.length <= text.length || !site.host.startsWith(text)) continue;
    if (site.typed === 0 && site.visits < minVisits) continue;
    const weight = siteWeight(site, now);
    total += weight;
    if (weight > bestWeight) {
      bestWeight = weight;
      best = site.host;
    }
  }
  return best && bestWeight >= MIN_WEIGHT && bestWeight > LEAD_SHARE * total ? best : undefined;
}

/// The most sites the page takes from the host.
export const MAX_NEW_TAB_SITES = 200;

/// Reads the host's `sites`, dropping malformed entries.
export function omnibarSites(value: unknown): OmnibarSite[] {
  if (!Array.isArray(value)) return [];
  const count = (item: unknown) => (typeof item === "number" && Number.isFinite(item) && item >= 0 ? item : 0);
  const sites: OmnibarSite[] = [];
  for (const item of value) {
    if (typeof item !== "object" || item === null) continue;
    const entry = item as Record<string, unknown>;
    const host = typeof entry.host === "string" ? entry.host.trim().toLowerCase().replace(/^www\./, "") : "";
    if (!host || /\s/.test(host)) continue;
    sites.push({ host, typed: count(entry.typed), visits: count(entry.visits), last: count(entry.last) });
    if (sites.length === MAX_NEW_TAB_SITES) break;
  }
  return sites;
}
