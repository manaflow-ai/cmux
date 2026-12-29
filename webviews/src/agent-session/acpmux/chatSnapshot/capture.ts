// Writes what the chat's page shows now as a snapshot (shared.ts): `<main id="root">` as drawn, with
// the transcript rows out of view left out, so its size is the visible window's and not the
// transcript's. Reads first (every rect and scroll offset), then edits only the detached copy, so
// it forces at most the one layout the page already needs for its next frame.
import {
  attributesOf,
  PAGE_STYLE_ID,
  SNAPSHOT_MAX_CHARS,
  SNAPSHOT_SCROLL_ATTRIBUTE,
  SNAPSHOT_SHEETS_ATTRIBUTE,
  SNAPSHOT_TRANSIENT_ATTRIBUTE,
  SNAPSHOT_VERSION,
  type ChatSnapshot,
} from "./shared";
import { usedNames, usedRules, type UsedNames } from "./usedRules";

/// The transcript's rows: absolutely placed, so leaving one out moves no other.
const ROW_SELECTOR = ".acpmux-row";
/// The transcript's scroller (VirtualTranscript), which the live page keeps at its latest row.
const TRANSCRIPT_SCROLL_SELECTOR = ".acpmux-scroll";
/// What a copy never carries: script, frames, and the page's own media (a copy cannot play it).
const DROPPED = "script, iframe, object, embed, frame, frameset, video, audio, canvas";

type Plan = { drop: boolean; scroll?: string; checked?: boolean; shadow?: ShadowRoot; style?: string };
const DROP_PLAN: Plan = { drop: true };

/// A length the style attribute writes rounded: the CSSOM writes a number with six significant digits,
/// so a row placed past a million pixels down a long chat (6000 turns) reads `top: 1.02621e+06px`, up
/// to 5 px from where the page drew it, and the copy drew each row that far off (the jump at the swap,
/// Leo, 2026-11-24, on a revive: "tons of layout shifts").
const ROUNDED_LENGTH = /^(\s*(top|height)\s*:\s*)(-?[\d.]+e[+-]?\d+px)(\s*)$/i;
const EXPONENT_RE = /\de[+-]?\d/i;

/// The number as a CSS length with no exponent (below 1e21 `toString` writes none).
const exactPx = (value: number) => `${Number(value.toFixed(3))}px`;

/// `element`'s style attribute with each rounded `top` and `height` written as drawn, from its box
/// (rows are absolutely placed in their thread; the spacer is a plain block). Undefined when none is.
function exactStyle(element: Element): string | undefined {
  const text = element.getAttribute("style");
  if (!text || !EXPONENT_RE.test(text)) return undefined;
  const html = element as HTMLElement;
  let box: DOMRect | undefined;
  let computed: CSSStyleDeclaration | undefined;
  let changed = false;
  const parts = text.split(";");
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    const match = ROUNDED_LENGTH.exec(part);
    if (!match) continue;
    if (!box) box = element.getBoundingClientRect();
    if (!computed) computed = element.ownerDocument.defaultView?.getComputedStyle(element);
    if (!computed) continue;
    let value: number | undefined;
    if (match[2]!.toLowerCase() === "top") {
      const parent = html.offsetParent as HTMLElement | null;
      if (!parent) continue;
      const marginTop = Number.parseFloat(computed.getPropertyValue("margin-top")) || 0;
      value = box.top - parent.getBoundingClientRect().top - parent.clientTop + parent.scrollTop - marginTop;
    } else {
      value = box.height;
      if (computed.getPropertyValue("box-sizing") !== "border-box") {
        value -=
          (Number.parseFloat(computed.getPropertyValue("padding-top")) || 0) +
          (Number.parseFloat(computed.getPropertyValue("padding-bottom")) || 0) +
          (Number.parseFloat(computed.getPropertyValue("border-top-width")) || 0) +
          (Number.parseFloat(computed.getPropertyValue("border-bottom-width")) || 0);
      }
    }
    if (!Number.isFinite(value)) continue;
    changed = true;
    parts[i] = `${match[1]}${exactPx(value)}${match[4]}`;
  }
  return changed ? parts.join(";") : undefined;
}

function planFor(element: Element, viewHeight: number): Plan | undefined {
  let plan: Plan | undefined;
  // What the next launch's first frame won't draw leaves the copy (``SNAPSHOT_TRANSIENT_ATTRIBUTE``).
  if (element.hasAttribute(SNAPSHOT_TRANSIENT_ATTRIBUTE)) return DROP_PLAN;
  if (element.matches(ROW_SELECTOR)) {
    const rect = element.getBoundingClientRect();
    if (rect.bottom < 0 || rect.top > viewHeight) return DROP_PLAN;
  }
  const scrolled = element.scrollTop > 0 || element.scrollLeft > 0;
  // A transcript that fit its window is at its end at offset 0, and is marked so too: a window a tab
  // row shorter overflows it, the live page opens it at its latest row, and a copy left at 0 drew every
  // row that far from there.
  if (scrolled || element.matches(TRANSCRIPT_SCROLL_SELECTOR)) {
    const atEnd = element.scrollHeight - element.clientHeight - element.scrollTop <= 1;
    if (scrolled || atEnd)
      plan = {
        drop: false,
        scroll: `${Math.round(element.scrollTop)},${Math.round(element.scrollLeft)}${atEnd ? ",end" : ""}`,
      };
  }
  // By tag, not `instanceof`: the page's realm is not always this module's (a test's window).
  const tag = element.tagName;
  // No field's text is written (``scrubFields``); a box's checked state is not text. Both ways: a
  // box checked in the markup and unchecked since keeps its `checked` attribute in a clone.
  if (tag === "INPUT") {
    const type = (element as HTMLInputElement).type;
    if (type === "checkbox" || type === "radio") {
      if (!plan) plan = { drop: false };
      plan.checked = (element as HTMLInputElement).checked;
    }
  }
  const style = exactStyle(element);
  if (style !== undefined) {
    if (!plan) plan = { drop: false };
    plan.style = style;
  }
  const shadow = element.shadowRoot;
  if (shadow) {
    if (!plan) plan = { drop: false };
    plan.shadow = shadow;
  }
  return plan;
}

function sheetText(sheet: CSSStyleSheet): string {
  try {
    const rules = sheet.cssRules;
    const len = rules.length;
    if (len === 0) return "";
    if (len === 1) return rules[0]!.cssText;
    const parts: string[] = [];
    for (let i = 0; i < len; i += 1) parts.push(rules[i]!.cssText);
    return parts.join("\n");
  } catch {
    return "";
  }
}

/// The open shadow root's markup as a declarative shadow root (its adopted sheets go by index, below).
function shadowTemplate(doc: Document, shadow: ShadowRoot): HTMLTemplateElement {
  const template = doc.createElement("template");
  template.setAttribute("shadowrootmode", "open");
  template.innerHTML = shadow.innerHTML;
  // Scroll offsets are not markup: a scrolled block inside the root (a code or diff block scrolled
  // sideways) keeps its offsets as the light DOM's do (``planFor``).
  const live = shadow.querySelectorAll("*");
  const copied = template.content.querySelectorAll("*");
  if (live.length === copied.length) {
    for (let index = 0; index < live.length; index += 1) {
      const element = live[index]!;
      if (element.scrollTop > 0 || element.scrollLeft > 0) {
        copied[index]!.setAttribute(
          SNAPSHOT_SCROLL_ATTRIBUTE,
          `${Math.round(element.scrollTop)},${Math.round(element.scrollLeft)}`,
        );
      }
    }
  }
  const dropped = template.content.querySelectorAll(DROPPED);
  for (let i = 0; i < dropped.length; i += 1) dropped[i]!.remove();
  return template;
}

/// Input types whose `value` is a label or a choice the page wrote, not something typed.
const LABEL_INPUTS = new Set(["button", "submit", "reset", "image", "checkbox", "radio", "range", "color"]);

/// Every field's text leaves the copy: a text input's `value` attribute (a controlled input's,
/// which carries what it shows, such as an API key in a sign-in field) and a textarea's text,
/// in the markup and in its shadow roots' templates. The chat's composer draft is the prompt
/// editor's own markup, not a field, so the copy still shows it.
function scrubFields(root: ParentNode): void {
  const fields = root.querySelectorAll("input, textarea");
  for (let i = 0; i < fields.length; i += 1) {
    const field = fields[i]!;
    if (field.tagName === "TEXTAREA") field.textContent = "";
    else if (!LABEL_INPUTS.has((field.getAttribute("type") ?? "text").toLowerCase())) field.removeAttribute("value");
  }
  const templates = root.querySelectorAll("template");
  for (let i = 0; i < templates.length; i += 1) scrubFields(templates[i]!.content);
}

function stripElementHandlers(element: Element): void {
  const attrs = element.attributes;
  for (let i = attrs.length - 1; i >= 0; i -= 1) {
    const name = attrs[i]!.name;
    if (name.length >= 2) {
      const c0 = name.charCodeAt(0);
      const c1 = name.charCodeAt(1);
      if ((c0 === 111 || c0 === 79) && (c1 === 110 || c1 === 78)) element.removeAttribute(name);
    }
  }
  if (element.tagName === "TEMPLATE") stripHandlers((element as HTMLTemplateElement).content);
}

function stripHandlers(root: ParentNode): void {
  // By shape, not `instanceof` (the page's realm is not always this module's).
  if ("attributes" in root) stripElementHandlers(root as Element);
  const elements = root.querySelectorAll("*");
  for (let i = 0; i < elements.length; i += 1) stripElementHandlers(elements[i]!);
}

function* snapshotElements(copy: Element, docElement: Element, body: Element): IterableIterator<Element> {
  yield copy;
  const descendants = copy.querySelectorAll("*");
  for (let i = 0; i < descendants.length; i += 1) yield descendants[i]!;
  yield docElement;
  yield body;
}

/// The theme's own sheet (WebTheme's bootstrap), which `<html>` already carries under the copy.
const THEME_STYLE_ID = "cmux-theme";

/// A sheet the Vite dev server injected: under `bun run dev` (web-live) the page's own stylesheet comes as
/// one `<style data-vite-dev-id>` per CSS file instead of the shipped page's one ``PAGE_STYLE_ID`` link.
const VITE_DEV_STYLE_ATTRIBUTE = "data-vite-dev-id";

/// The page's sheets beside its main one, in order: `<style>` elements (the person's theme.css,
/// a chunk's rules) and the document's adopted sheets, each cut to the rules the copy can use
/// (usedRules.ts). The main sheet is never carried: the page that paints the copy links it. Under the
/// dev server that sheet is Vite's tags, so they are left out as the link is: carried, they were about
/// 306 KB of rules from 71 tags, over ``SNAPSHOT_MAX_CHARS``, and no copy of any dev chat was ever kept
/// ("forgot: too large").
function pageStyles(doc: Document, used: UsedNames, alsoNamed: string): string[] {
  const out: string[] = [];
  const styles = doc.querySelectorAll("style");
  for (let i = 0; i < styles.length; i += 1) {
    const style = styles[i]!;
    if (style.id === PAGE_STYLE_ID || style.id === THEME_STYLE_ID || style.closest("#root")) continue;
    if (style.hasAttribute(VITE_DEV_STYLE_ATTRIBUTE)) continue;
    if (style.sheet) {
      const text = usedRules(style.sheet, used, alsoNamed);
      if (text.length > 0) out.push(text);
    }
  }
  const adopted = doc.adoptedStyleSheets;
  if (adopted) {
    for (let i = 0; i < adopted.length; i += 1) {
      const text = usedRules(adopted[i]!, used, alsoNamed);
      if (text.length > 0) out.push(text);
    }
  }
  return out;
}

/// Why the last ``captureSnapshot`` gave none (empty when it gave one), for the page's writes record
/// and the host's (live.ts).
let missed = "";
export function captureMiss(): string {
  return missed;
}

/// The snapshot of `doc` as it shows now, drawn in the theme `theme` keys, or undefined when it
/// shows no chat or the visible window is larger than ``SNAPSHOT_MAX_CHARS``.
export function captureSnapshot(doc: Document, theme: string): ChatSnapshot | undefined {
  const view = doc.defaultView;
  const live = doc.getElementById("root");
  missed = "no chat drawn";
  if (!theme || !view || !live || !doc.body || live.childElementCount === 0) return undefined;
  const viewHeight = view.innerHeight;
  const liveElements = live.querySelectorAll("*");
  const plans: (Plan | undefined)[] = [];
  for (let i = 0; i < liveElements.length; i += 1) plans.push(planFor(liveElements[i]!, viewHeight));
  const copy = live.cloneNode(true) as HTMLElement;
  // The live root is held at opacity 0 while a drawn copy covers it (paint.ts, until the swap): a
  // write in that time must not keep an invisible root.
  copy.style.removeProperty("opacity");
  if (copy.getAttribute("style") === "") copy.removeAttribute("style");
  const copyElements = copy.querySelectorAll("*");
  missed = "the copy's elements differ";
  if (copyElements.length !== liveElements.length) return undefined;
  const sheets = new Map<CSSStyleSheet, number>();
  for (let index = 0; index < copyElements.length; index += 1) {
    const plan = plans[index];
    if (!plan) continue;
    const element = copyElements[index]!;
    if (plan.drop) {
      element.remove();
      continue;
    }
    if (plan.scroll) element.setAttribute(SNAPSHOT_SCROLL_ATTRIBUTE, plan.scroll);
    if (plan.style !== undefined) element.setAttribute("style", plan.style);
    if (plan.checked === true) element.setAttribute("checked", "");
    else if (plan.checked === false) element.removeAttribute("checked");
    if (plan.shadow) {
      const adopted = plan.shadow.adoptedStyleSheets;
      if (adopted && adopted.length > 0) {
        let indexes = "";
        for (let i = 0; i < adopted.length; i += 1) {
          const sheet = adopted[i]!;
          let at = sheets.get(sheet);
          if (at === undefined) {
            at = sheets.size;
            sheets.set(sheet, at);
          }
          indexes = i === 0 ? String(at) : `${indexes},${at}`;
        }
        element.setAttribute(SNAPSHOT_SHEETS_ATTRIBUTE, indexes);
      }
      element.prepend(shadowTemplate(doc, plan.shadow));
    }
  }
  const dropped = copy.querySelectorAll(DROPPED);
  for (let i = 0; i < dropped.length; i += 1) dropped[i]!.remove();
  stripHandlers(copy);
  scrubFields(copy);
  const html = copy.outerHTML;
  const sheetTexts: string[] = [];
  let sheetChars = 0;
  for (const sheet of sheets.keys()) {
    const text = sheetText(sheet);
    sheetTexts.push(text);
    sheetChars += text.length;
  }
  const root = attributesOf(doc.documentElement);
  const body = attributesOf(doc.body);
  const used = usedNames(snapshotElements(copy, doc.documentElement, doc.body));
  const styles = pageStyles(doc, used, `${html}\n${root.style ?? ""}\n${body.style ?? ""}`);
  let styleChars = 0;
  for (let i = 0; i < styles.length; i += 1) styleChars += styles[i]!.length;
  const total = html.length + sheetChars + styleChars;
  if (total > SNAPSHOT_MAX_CHARS) {
    missed = `too large: markup ${html.length}, shadow sheets ${sheetTexts.length} of ${sheetChars}, page sheets ${styles.length} of ${styleChars} chars`;
    return undefined;
  }
  missed = "";
  return {
    v: SNAPSHOT_VERSION,
    html,
    width: view.innerWidth,
    height: view.innerHeight,
    root,
    body,
    sheets: sheetTexts,
    styles,
    theme,
    savedAt: Date.now(),
  };
}
