// The theme's colours as this page resolves them, for the app's Metal transcript (schema.ts `MetalColors`): what each of
// the app's colours is for (its `MacColor` names, MacAgentPanePalette.swift) and the CSS the page paints that with. A
// hidden probe in the transcript's tree (Source.tsx) resolves each through the stylesheets, the host's theme and the
// person's own theme.css, so the app draws any theme as the page does. Each is read again only when the theme may have
// changed (`watchPageColors`), and never while the theme's colours are still moving.
import { parseComputedColor, type RGBA } from "../../../backdrop";
import { SELECTION_BASE } from "../../../ui/adaptiveSelection";
import { diffColors } from "../diffTheme";
import type { MetalColors } from "./schema";

/**
 * A colour: its name, the CSS colour it is (or the first of several that resolves), and the colour it is drawn over when
 * the app draws it opaque (an earlier name). Without `over` it is sent as the page has it, translucent or not. With
 * `from`, the page paints it in place of that one (a hover's wash where the chip's own was) while the app lays it over
 * it: it is sent as what, over `from`, makes the page's. The page's own variables where the rule has one; a rule's inline
 * mix is repeated here with the file and selector it is from. A name with `_` is only what another is drawn over, and is
 * not sent.
 */
type Role = readonly [name: string, css: string | readonly string[], over?: string, from?: string];

/** `color-mix(in srgb, ink share%, transparent)`: a share of an ink over nothing, as the stylesheets mix their washes. */
const share = (ink: string, percent: number) => `color-mix(in srgb, ${ink} ${percent}%, transparent)`;
const TEXT = "var(--cv-text)";
const MUTED = "var(--cv-text-muted)";

/** Shiki's role of ANSI slot `slot` (syntax-theme.ts `agentSyntaxColor`), as the code card draws it. */
const ansi = (slot: number) => `var(--agent-ansi-${slot})`;

/** Pierre's deletion fill (`@pierre/diffs` style, `:host --diffs-bg-deletion`, over the clear `--diffs-bg` the cards give
 * it): what a removed line's bar leaves between its dashes. */
const DELETION_BACK = `light-dark(color-mix(in lab, transparent 88%, ${diffColors.deletion}), color-mix(in lab, transparent 80%, ${diffColors.deletion}))`;

/** A sender's tone as text (subagents.css `[data-agent-tone="N"]` and `--agent-tone-ink`: 72% of the tone toward the
 * text, 58% under `:root[data-theme="light"]`), by its slot of the terminal's palette and the stylesheet's fallback. */
const tone = (slot: number, fallback: string) => {
  const ink = (percent: number) =>
    `color-mix(in srgb, var(--agent-ansi-${slot}, ${fallback}) ${percent}%, var(--agent-text))`;
  return `light-dark(${ink(58)}, ${ink(72)})`;
};

export const PAGE_COLOR_ROLES: readonly Role[] = [
  // What paints under the transcript (WebTheme.swift's html rule), and what most colours are drawn over.
  ["page", "var(--cmux-surface-background, var(--agent-page-bg))"],
  ["text", TEXT, "page"],
  ["muted", MUTED, "page"],
  // A tool row's words (conversation.css --cv-activity-text).
  ["activity", "var(--cv-activity-text)", "page"],
  // A card: code, a tool's output, an error, the edited files (desktop.css --ds-surface-card); its ring and the rules in it.
  ["card", "var(--ds-surface-card)", "page"],
  ["cardRing", "var(--ds-surface-card-line)", "card"],
  // Inline code's wash, a fence's words and its header's buttons (conversation.css .cv-code, .cv-codeblock).
  ["inlineCodeBackground", "var(--cv-code-bg)", "page"],
  ["codeText", "var(--cv-codeblock-text)", "card"],
  ["codeActions", "var(--cv-codeblock-actions)", "card"],
  // A table's Open and Copy (conversation.css .cv-iconbtn in .cv-table-tools: the muted ink), over the page.
  ["tableTools", MUTED, "page"],
  // A prompt's bubble: its glass tint (conversation.css `.acpmux-shell .cv-user__bubble` --glass-tint).
  [
    "bubble",
    "var(--cv-user-bubble-tint, color-mix(in srgb, var(--agent-text) var(--cv-user-bubble-fill, 14%), transparent))",
    "page",
  ],
  // Inline code in a prompt's bubble (conversation.css `.cv-user__bubble .cv-code`): a look's bubble ink at 10%
  // (`--cv-bubble-ink-wash`), else the chat's code wash, over the bubble.
  ["bubbleCodeBackground", [share("var(--cv-user-bubble-text)", 10), "var(--cv-code-bg)"], "bubble"],
  // A link, and its underline at rest (conversation.css .cv-link: its colour at 40%).
  ["link", "var(--agent-link)", "page"],
  ["linkLine", share("var(--agent-link)", 40)],
  // Rules: a break, the "Worked for" line; a quote's bar and a table's head; a table's rows (conversation.css .cv-hr,
  // .cv-quote, .cv-table th, .cv-table td).
  ["rule", "var(--cv-rule)", "page"],
  ["strongRule", "var(--cv-strong-rule)", "page"],
  ["tableRule", "var(--cv-table-rule, color-mix(in srgb, var(--cv-fg) 9%, transparent))", "page"],
  // An edit's diff (diffTheme.ts `diffColors`, over a card): a changed line's and its number's tints, the bar's ink.
  ["diffAddLine", diffColors.additionLine],
  ["diffDeleteLine", diffColors.deletionLine],
  ["diffAddGutter", diffColors.additionGutter],
  ["diffDeleteGutter", diffColors.deletionGutter],
  ["diffAddText", diffColors.addition, "card"],
  ["diffDeleteText", diffColors.deletion, "card"],
  ["_deleteGutter", diffColors.deletionGutter, "card"],
  ["diffDeleteGap", DELETION_BACK, "_deleteGutter"],
  ["diffSeparator", diffColors.separator],
  // A file's counts on its line and in its header (conversation.css .cv-edit-diff__add, .cv-edit-diff__del).
  ["diffAddCount", "color-mix(in srgb, var(--agent-diff-add) 90%, var(--agent-text))", "page"],
  ["diffDeleteCount", "color-mix(in srgb, var(--agent-diff-del) 90%, var(--agent-text))", "page"],
  // A failed call's word, an error's icon, a shell's exit code (conversation.css .cv-tool__failed, .cv-turn-error__icon).
  ["failure", "var(--agent-status-failure)", "page"],
  // Code's colours (syntax-theme.ts): Shiki's roles and the Markdown in a fence, by the terminal's slot, over the card.
  ["comment", ansi(8), "card"],
  ["string", ansi(2), "card"],
  ["constant", ansi(3), "card"],
  ["keyword", ansi(5), "card"],
  ["function", ansi(4), "card"],
  ["type", ansi(6), "card"],
  ["tag", ansi(1), "card"],
  ["listMark", ansi(9), "card"],
  ["inkRaw", ansi(10), "card"],
  ["inkStrong", ansi(11), "card"],
  ["inkHeading", ansi(12), "card"],
  ["inkSlant", ansi(13), "card"],
  ["inkLink", ansi(14), "card"],
  // A picture's frame until it loads (chips.css .cv-thumb: a card with the text at 10% inside its edge), and the
  // hairline over a loaded one (.cv-thumb--sized .cv-thumb__img).
  ["imageOutline", share("var(--cv-fg)", 10), "card"],
  ["mediaOutline", share("var(--cv-fg)", 12)],
  // The edited-files card (EditedFilesCard.css): its fill, its icon's tile, its counts (styles.css .acpmux-diff-add,
  // .acpmux-diff-del) and its ring over the files' lines (styles.css .acpmux-edited::after).
  ["editCard", "var(--ds-surface-card)", "page"],
  ["editBox", "var(--ds-surface-inset)", "editCard"],
  ["editAdd", "color-mix(in srgb, var(--acpmux-add) 90%, var(--agent-text))", "editCard"],
  ["editDelete", "color-mix(in srgb, var(--acpmux-del) 90%, var(--agent-text))", "editCard"],
  ["editCardEdge", "var(--ds-surface-card-line)"],
  // A card's buttons under the pointer (conversation.css .cv-iconbtn:hover). They have no :active fill: a press keeps it.
  ["controlHover", "var(--ds-surface-hover)", "card"],
  ["controlPressed", "var(--ds-surface-hover)", "card"],
  // An error card's buttons (conversation.css .cv-turn-error__primary and its :hover, .cv-turn-auth-action's border).
  ["actionFill", "var(--transient-action-fill)", "card"],
  ["actionFillHover", "color-mix(in srgb, var(--transient-action-fill) 88%, var(--ds-color-fg))", "card"],
  ["actionInk", "var(--transient-action-ink)", "actionFill"],
  // The sign-in link's own under the pointer (.cv-turn-auth-action:hover).
  ["actionHover", share("var(--agent-accent)", 10), "card"],
  ["controlLine", "var(--ds-surface-control-line)", "card"],
  // Another agent's name chip (conversation.css --cv-chip-bg, --cv-chip-ink) and the five sender tones.
  ["agentTag", "var(--cv-chip-bg)", "page"],
  ["agentTagInk", "var(--cv-chip-ink)", "page"],
  ["tone0", tone(2, "#3fb950"), "page"], // colour-allow: the rule's own fallback
  ["tone1", tone(5, "#a371f7"), "page"], // colour-allow: the rule's own fallback
  ["tone2", tone(3, "#d29922"), "page"], // colour-allow: the rule's own fallback
  ["tone3", tone(6, "#39c5cf"), "page"], // colour-allow: the rule's own fallback
  ["tone4", tone(13, "#db61a2"), "page"], // colour-allow: the rule's own fallback
  // A sender's name under the pointer, where a click opens its chat (AgentTag.css): its ring is inside its edge.
  ["senderHover", share(TEXT, 16), "page"],
  ["senderRing", share(TEXT, 30), "senderHover"],
  // An opened message's ring (AgentMessageRow.css card look), on the card.
  ["messageRing", share(TEXT, 12), "card"],
  // What the Chief showed its agent with a prompt (conversation.css .cv-user__context-text).
  ["contextFill", "var(--cv-bubble)", "page"],
  // The thumb of an output's box: its muted ink at 38% (scrollers.ts SIDEWAYS_THUMB, .cv-shell__body's colour).
  ["outputThumb", share(MUTED, 38)],
  // Around a reply's words: a path chip's dots (chips.css .cv-chip__label, and an elsewhere chip's in the muted ink), a
  // chip's quieter words (cmuxLinkChip.css), a footnote's number and the rule over the notes (conversation.css .cv-fnref,
  // .cv-footnotes), a task's box (markdown-task-checkbox.css in .cv-checkbox's muted ink), a prompt's quote bar.
  ["dots", share(TEXT, 55)],
  ["mutedDots", share("var(--cv-text-dim)", 55)],
  ["quietInk", share(TEXT, 78)],
  ["noteInk", "var(--cv-link)"],
  ["notesRule", "var(--cv-faint-rule)"],
  ["taskFill", share(MUTED, 10)],
  ["taskLine", share(MUTED, 45)],
  ["askedBar", share(MUTED, 58)],
  // A session chip's plate under the pointer, in place of its plate at rest (startedSessions.css .acpmux-started-chip).
  ["_chipPlate", "var(--ds-surface-inset)"],
  ["badgeHover", share(TEXT, 16), undefined, "_chipPlate"],
  // A note's chip (annotations.css .cv-annotation-chip), opaque on the page's solid surface.
  ["notesFill", "color-mix(in srgb, var(--agent-text) 9%, var(--cmux-surface-solid, Canvas))", "page"],
  // What a prompt was sent with: a file's plate and ring (conversation.css `.cv-user__inline-file > .acpmux-file-chip`;
  // inside .acpmux-shell, styles.css --agent-border-strong), a picture's plate and outline (conversation.css's sent image),
  // a plate under the pointer in place of its own (--agent-control-hover).
  ["chipFill", "var(--agent-control)"],
  ["chipLine", "var(--agent-border-strong)", "page"],
  ["pieceBack", "var(--ds-surface-inset)"],
  ["pieceOutline", share("var(--agent-text)", 16)],
  ["pieceHover", "var(--agent-control-hover)", undefined, "chipFill"],
  // Its words in the bubble's glass (glass.css: the secondary ink is the text at --ds-glass-ink-secondary), a pick's
  // title (composerAttachments.css .acpmux-paste-chip__title), the ink on its number over the accent.
  [
    "softInk",
    "color-mix(in srgb, var(--agent-text, var(--cmux-text, CanvasText)) var(--ds-glass-ink-secondary), transparent)",
  ],
  ["strongInk", share("var(--agent-text)", 88)],
  ["_accent", "var(--agent-accent)", "page"],
  ["pageInk", "var(--agent-on-accent, var(--agent-page-bg, #fff))", "_accent"], // colour-allow: the rule's own fallback
  // A clip's length on its still (conversation.css .cv-user__video-length: the rule's own black and white).
  ["scrim", "rgb(0 0 0 / 0.55)"], // colour-allow: the rule's own, over a picture
  ["scrimInk", "#fff", "scrim"], // colour-allow: the rule's own, over a picture
  // The line over what came since the last visit (unread.css --unread-accent), and a chart's bar
  // (conversation.css .cv-diagram__bar).
  ["unread", "var(--cmux-app-accent, var(--agent-text))", "page"],
  ["chartInk", share("var(--agent-text)", 70), "card"],
  // A comment on a reply's words (annotations.css: its marker, the number on it, the words' wash; .cv-annotation-layer's
  // hover) and the popover over a selection (surface.css's popover role; colors.css has its fill).
  ["noteMark", "var(--cmux-app-accent, var(--agent-text))"],
  ["noteMarkInk", "var(--cmux-app-on-accent, var(--agent-on-accent, var(--cmux-surface-solid, Canvas)))"],
  ["noteWash", "var(--cv-annotation-highlight)"],
  ["popover", "var(--metal-popover)", "page"],
  ["popoverLine", "var(--surface-popover-stroke)"],
  ["popoverHover", `var(--acpmux-pill-hover, ${share("var(--agent-text)", 8)})`],
  // The theme's own selection colour, before the app fits it to what it sits on (ui/adaptiveSelection.ts).
  ["selection", SELECTION_BASE],
];

const ROUND = 1000;
const ALPHA_ROUND = 10_000;

/** What, painted over `bottom`, gives `total` (source over), where the page paints `total` in place of `bottom`. */
function under(total: RGBA, bottom: RGBA): RGBA {
  if (bottom.a >= 1 || total.a <= bottom.a) return total;
  const a = (total.a - bottom.a) / (1 - bottom.a);
  const channel = (whole: number, back: number) => (whole * total.a - back * bottom.a * (1 - a)) / a;
  return { r: channel(total.r, bottom.r), g: channel(total.g, bottom.g), b: channel(total.b, bottom.b), a };
}

/** `top` painted over `bottom`, both maybe translucent (source over). */
function over(top: RGBA, bottom: RGBA): RGBA {
  const a = top.a + bottom.a * (1 - top.a);
  if (a === 0) return { r: 0, g: 0, b: 0, a: 0 };
  const channel = (front: number, back: number) => (front * top.a + back * bottom.a * (1 - top.a)) / a;
  return { r: channel(top.r, bottom.r), g: channel(top.g, bottom.g), b: channel(top.b, bottom.b), a };
}

/** The probe's own colour while it reads: what an edge falls back to when a colour names a variable that is not there. */
const UNSET = "rgb(1, 2, 3)"; // colour-allow: a mark on the probe, never drawn

/**
 * `css` as the probe computes it, in sRGB whatever space it mixes in (`oklab()` and the like become `color(srgb ...)`). Null
 * when it names a variable no rule sets (and gives it no fallback): a fill then falls back to clear and an edge to the
 * probe's own colour, where a colour that resolves is the same in both.
 */
function resolve(probe: HTMLElement, css: string): RGBA | null {
  const { style } = probe;
  const mixed = `color-mix(in srgb, ${css} 100%, transparent)`;
  style.backgroundColor = style.borderTopColor = "";
  style.backgroundColor = style.borderTopColor = mixed;
  if (!style.backgroundColor) return null;
  const computed = probe.ownerDocument.defaultView!.getComputedStyle(probe);
  const fill = computed.backgroundColor;
  if (fill !== computed.borderTopColor) return null;
  const color = parseComputedColor(fill);
  if (!color || ![color.r, color.g, color.b, color.a].every(Number.isFinite)) return null;
  return color;
}

/** The first of `css` that resolves (`resolve`). */
function firstOf(probe: HTMLElement, css: readonly string[]): RGBA | null {
  for (const one of css) {
    const color = resolve(probe, one);
    if (color) return color;
  }
  return null;
}

/** Whether the host's theme is still moving to its new colours (WebTheme.swift's transition on the root). */
export function settling(doc: Document): boolean {
  return (
    doc.documentElement.getAnimations?.().some((one) => Boolean((one as CSSTransition).transitionProperty)) ?? false
  );
}

/** The theme's colours through `probe`, an element in the transcript's tree; undefined while they move. A colour the
 * page cannot resolve is left out: the app keeps its own for it. Reads styles: never in a commit. */
export function readPageColors(probe: HTMLElement): MetalColors | undefined {
  const doc = probe.ownerDocument;
  if (!doc.defaultView || !probe.isConnected || settling(doc)) return undefined;
  const resolved = new Map<string, RGBA>();
  const roles: MetalColors["roles"] = {};
  probe.style.color = UNSET;
  const clamp = (value: number) => Math.min(255, Math.max(0, value));
  for (const [name, css, on, instead] of PAGE_COLOR_ROLES) {
    const own = typeof css === "string" ? resolve(probe, css) : firstOf(probe, css);
    const base = on === undefined ? undefined : resolved.get(on);
    const replaced = instead === undefined ? undefined : resolved.get(instead);
    if (!own || (on !== undefined && !base) || (instead !== undefined && !replaced)) continue;
    const laid = replaced ? under(own, replaced) : own;
    const color = base ? over(laid, base) : laid;
    resolved.set(name, color);
    if (name.startsWith("_")) continue;
    const round = (value: number) => Math.round(value * ROUND) / ROUND;
    const channel = (value: number) => round(clamp(value));
    roles[name] = [
      channel(color.r),
      channel(color.g),
      channel(color.b),
      Math.round(color.a * ALPHA_ROUND) / ALPHA_ROUND,
    ];
  }
  probe.style.color = probe.style.backgroundColor = probe.style.borderTopColor = "";
  // None (a document with no stylesheets' engine, as in jsdom): nothing to tell.
  if (!Object.keys(roles).length) return undefined;
  return { dark: doc.documentElement.dataset.theme === "dark", roles };
}

/** Root attributes that do not change a colour: the selection's fill is set in `style` on every selection change, and
 * the theme's own variables there come with the host's `cmux-theme` event. */
const QUIET_ATTRIBUTES = new Set(["style"]);

/** Calls `changed` whenever the theme's colours may have changed: the host applied a theme (its `cmux-theme` event, also
 * once its transition ends), the system's scheme flipped, a root attribute a stylesheet reads changed, or a stylesheet
 * came or changed (the person's theme.css, paneTheme.ts). */
export function watchPageColors(doc: Document, changed: () => void): () => void {
  const view = doc.defaultView;
  if (!view) return () => {};
  view.addEventListener("cmux-theme", changed);
  const scheme = view.matchMedia?.("(prefers-color-scheme: dark)");
  scheme?.addEventListener?.("change", changed);
  const root = new view.MutationObserver((records) => {
    if (records.some(({ attributeName }) => !attributeName || !QUIET_ATTRIBUTES.has(attributeName))) changed();
  });
  root.observe(doc.documentElement, { attributes: true });
  // Only a stylesheet's coming, going or text: the head's title changes with the chat.
  const sheet = (node: Node | null) => node?.nodeName === "STYLE" || node?.nodeName === "LINK";
  const sheets = new view.MutationObserver((records) => {
    const touched = ({ target, addedNodes, removedNodes }: MutationRecord) =>
      sheet(target) || sheet(target.parentNode) || [...addedNodes, ...removedNodes].some(sheet);
    if (records.some(touched)) changed();
  });
  sheets.observe(doc.head, { childList: true, subtree: true, characterData: true });
  return () => {
    view.removeEventListener("cmux-theme", changed);
    scheme?.removeEventListener?.("change", changed);
    root.disconnect();
    sheets.disconnect();
  };
}
