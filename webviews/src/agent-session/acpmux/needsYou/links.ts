// An agent points at an open ask instead of restating it: `cmux://needs-you/<permissionId>` (any
// build's scheme), the id `acpmux pending --json` prints as `needsYou`. In a reply it draws as a
// chip (conversation/Markdown.tsx) that opens the header's Needs you list on that ask; the page
// handles it, so the link never leaves the pane.
import { askItemId } from "./model";

/// What a permission id may hold in a link (acpmux ids are UUIDs; DeepLink's token rule).
const TOKEN = /^[A-Za-z0-9._-]{1,200}$/;
const SCHEME_SUFFIX = /^[a-z0-9-]+$/;
const DEFAULT_PREFIX = "cmux://needs-you/";
const AUTHORITY = "://needs-you/";
const MIN_LINK_LEN = 18; // "cmux://needs-you/" (17) + 1 token char

/// The Needs you item a link names, or undefined for any other text.
export function needsYouTarget(href: string): string | undefined {
  let raw = href;
  let len = raw.length;
  if (len < MIN_LINK_LEN) return undefined;

  const first = raw.charCodeAt(0);
  if (first !== 99) {
    // Fast-reject non-whitespace ASCII links (https://, file://, #anchor, etc.) without trim or regex.
    if (first > 32 && first <= 127) return undefined;
    raw = raw.trim();
    len = raw.length;
    if (len < MIN_LINK_LEN || raw.charCodeAt(0) !== 99) return undefined;
  } else {
    const last = raw.charCodeAt(len - 1);
    if (last <= 32 || last > 127) {
      raw = raw.trim();
      len = raw.length;
      if (len < MIN_LINK_LEN) return undefined;
    }
  }

  let idStart: number;
  if (raw.charCodeAt(4) === 58) {
    // Common path: standard `cmux://needs-you/<id>` without regex exec array allocation.
    if (!raw.startsWith(DEFAULT_PREFIX)) return undefined;
    idStart = 17;
  } else {
    if (
      raw.charCodeAt(1) !== 109 ||
      raw.charCodeAt(2) !== 117 ||
      raw.charCodeAt(3) !== 120 ||
      raw.charCodeAt(4) !== 45
    ) {
      return undefined;
    }
    const authIdx = raw.indexOf(AUTHORITY, 5);
    if (authIdx <= 5 || !SCHEME_SUFFIX.test(raw.slice(5, authIdx))) return undefined;
    idStart = authIdx + 13;
  }

  const idLen = len - idStart;
  if (idLen < 1 || idLen > 200) return undefined;
  const id = raw.slice(idStart);
  return TOKEN.test(id) ? askItemId(id) : undefined;
}

/// The link for an ask, in `scheme` (the build's, links.ts `linkScheme`).
export function needsYouLink(permissionId: string, scheme = "cmux"): string | undefined {
  const len = permissionId.length;
  if (len < 1 || len > 200) return undefined;
  return TOKEN.test(permissionId) ? `${scheme}://needs-you/${permissionId}` : undefined;
}

/// Whether the header's list is off (data-needs-you="off" on <html>: the Debug choice, or the App
/// Store's Needs You item not installed); a link then draws as its text. NeedsYou.tsx `needsYouMode`
/// reads the same attribute; this one stays here so a reply's Markdown does not load the list.
export function needsYouListOff(
  root: { dataset: DOMStringMap } | undefined = globalThis.document?.documentElement,
): boolean {
  return root?.dataset.needsYou === "off";
}

type Opener = (itemId?: string) => void;
const openers = new Set<Opener>();

/// The header's list registers here while it is mounted; it opens on the item asked for.
export function onOpenNeedsYou(opener: Opener): () => void {
  openers.add(opener);
  return () => void openers.delete(opener);
}

/// Opens the Needs you list, on `itemId` when given. False when no list is mounted (the toggle is
/// off, or the page has no header).
export function openNeedsYou(itemId?: string): boolean {
  for (const opener of openers) opener(itemId);
  return openers.size > 0;
}
