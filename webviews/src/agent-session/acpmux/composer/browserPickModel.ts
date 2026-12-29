// A browser pick's data (composer/BrowserPickChip.tsx): whether a text attachment is one, what its
// card says, and the chip's rows. The browser's element picker (Swift BrowserDesignModeCards) sends
// each pick as one text attachment whose text is the whole card: its number, the person's comment,
// the page and the element. The prompt sends that card whole (attachments.ts `promptText`), its
// crop after it; the chip is only how it is drawn: the pick's number (the pin on the page), its
// comment, and the element and page under it. David Beyer, 2026-11-20: "I like the way Codex does it".
import type { Translate } from "../i18n";
import type { ChipLabelPart } from "./contentChipModel";
import { pickSnippet } from "./uiPickModel";

/// The card's first line (Swift BrowserDesignModeCards `agentText`).
export const BROWSER_PICK_HEADER = "Design mode highlight from the cmux browser.";
/// The id prefix of a pick's attachment (Swift BrowserDesignModeCards: `design-<hash>`).
const ID_PREFIX = "design-";

/// What a card says; a field the card leaves out is unset.
export type BrowserPick = { number?: number; comment?: string; tag?: string; host?: string; text?: string };

/// The labelled lines of a card. A value may run over several lines, up to the next label.
const LABEL =
  /^(Pick|Comment|Page|Element|Selector|Other selectors|XPath|React components|Component source|Text|Computed styles|HTML|Edits made in design mode): ?(.*)$/;
const ANGLE_BRACKETS_RE = /^<|>$/g;
const WS_RUN_RE = /\s+/g;

/// Whether a text attachment (or a sent block's name and body) is a browser pick: its id is the
/// picker's, or its text is a pick's card.
export function isBrowserPick(attachment: { id?: string; text?: string }): boolean {
  if (attachment.id?.startsWith(ID_PREFIX) && attachment.text !== undefined) return true;
  return firstLine(attachment.text ?? "") === BROWSER_PICK_HEADER;
}

/// The card's fields.
export function parseBrowserPick(card: string): BrowserPick | undefined {
  const len = card.length;
  let pos = 0;
  let foundHeader = false;
  let fields: Map<string, string> | undefined;
  let current: string | undefined;
  while (pos <= len) {
    let end = pos;
    while (end < len) {
      const code = card.charCodeAt(end);
      if (code === 10 || code === 13) break;
      end += 1;
    }
    const line = pos === 0 && end === len ? card : card.slice(pos, end);
    pos = end < len ? (card.charCodeAt(end) === 13 && card.charCodeAt(end + 1) === 10 ? end + 2 : end + 1) : len + 1;
    if (!foundHeader) {
      if (line.trim() === BROWSER_PICK_HEADER) {
        foundHeader = true;
        fields = new Map<string, string>();
      }
      continue;
    }
    const match = LABEL.exec(line);
    if (match) {
      current = match[1]!;
      if (!fields!.has(current)) fields!.set(current, match[2]!);
      else current = undefined;
    } else if (current) {
      fields!.set(current, `${fields!.get(current)!}\n${line}`);
    }
  }
  if (!foundHeader || !fields) return undefined;
  const value = (key: string) => fields.get(key)?.trim() || undefined;
  const pick: BrowserPick = {};
  const number = Number.parseInt(value("Pick") ?? "", 10);
  if (Number.isFinite(number) && number > 0) pick.number = number;
  const comment = value("Comment");
  if (comment) pick.comment = comment;
  const tag = value("Element")?.replace(ANGLE_BRACKETS_RE, "");
  if (tag) pick.tag = tag;
  const host = hostOf(value("Page"));
  if (host) pick.host = host;
  const text = value("Text");
  if (text) pick.text = text.replace(WS_RUN_RE, " ");
  return pick;
}

/// The chip's rows: the pick's number (its badge), the title (the comment, or with none the element
/// and a snippet of its text) and the caption (the kind, the element, the page). A card that does not
/// parse reads as the attachment's name over the kind.
export function browserPickRows(
  t: Translate,
  name: string,
  card: string,
): { number?: number; title: ChipLabelPart[]; caption: ChipLabelPart[] } {
  const kind: ChipLabelPart = { part: "kind", text: t("composer.browserPick.kind") };
  const pick = parseBrowserPick(card);
  if (!pick) return { title: [{ part: "name", text: name }], caption: [kind] };
  const caption: ChipLabelPart[] = [kind];
  if (pick.comment) {
    if (pick.tag) caption.push({ part: "element", text: pick.tag });
    if (pick.host) caption.push({ part: "host", text: pick.host });
    const title: ChipLabelPart[] = [{ part: "comment", text: pick.comment }];
    return pick.number === undefined ? { title, caption } : { number: pick.number, title, caption };
  }
  const title: ChipLabelPart[] = [{ part: "name", text: pick.tag ?? name }];
  if (pick.text) title.push({ part: "snippet", text: t("composer.uiPick.snippet", { text: pickSnippet(pick.text) }) });
  if (pick.host) caption.push({ part: "host", text: pick.host });
  return pick.number === undefined ? { title, caption } : { number: pick.number, title, caption };
}

const FAST_PICK_HOST_RE =
  /^https?:\/\/((?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?:[/?#]|$)/i;

function hostOf(page: string | undefined): string | undefined {
  if (!page) return undefined;
  const fast = FAST_PICK_HOST_RE.exec(page);
  if (fast) return fast[1]!.toLowerCase();
  try {
    const url = new URL(page);
    if (url.protocol === "file:") {
      const slash = url.pathname.lastIndexOf("/");
      return decodeURIComponent(slash < 0 ? url.pathname : url.pathname.slice(slash + 1)) || undefined;
    }
    return url.host || undefined;
  } catch {
    return undefined;
  }
}

function firstLine(text: string): string {
  const nl = text.indexOf("\n");
  const cr = text.indexOf("\r");
  const end = nl < 0 ? cr : cr < 0 ? nl : nl < cr ? nl : cr;
  return (end < 0 ? text : text.slice(0, end)).trim();
}
