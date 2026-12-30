import React, {
  useCallback,
  useEffect,
  useImperativeHandle,
  useInsertionEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { holdFlag } from "./heldFlag";
import { KeyHint } from "../../ui/KeyHint";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useUnsettledHeight } from "./conversation/unsettledHeights";
import { PASTE_FILE_CHARS } from "./pastedText";
import { escapeDefinitions, insertReplyQuote } from "./quoteReply";
import { pasteIsOnlyFileNames } from "./attachments";
import { htmlText, pastedPlainText } from "./pasteText";
import { installPlainPaste, isPlainPaste, markPlainPaste, plainPasteWords } from "./composer/plainPaste";
import { htmlHasBlocks, htmlMarkdown, looksLikeMarkdown } from "./richClipboard";
import { COMPOSER_READY_EVENT } from "./composerFocus";
import { liftInlineImages, withoutMarkdownImages } from "./inlineImages";
import { isImeKeyEvent } from "../../pages/shared/imeKeys";
import { activeFormats, applyFormat, type MarkdownFormat } from "./markdownFormat";
import "./markdownField.css";
import { followScrollEdges } from "./summary/scrollEdges";
import { clearEchoes, consumeEcho, createEchoRing, pushEcho, type EchoRing } from "./markdownFieldModel";
import {
  inlineAttachmentNode,
  inlineIds,
  inlinePlugin,
  insertInline,
  type InlinePlace,
  orderInline,
  placeTokensIn,
  removeInline,
  type SelectionPart,
  selectionParts,
  sliceHoldsInline,
  wholeSelected,
  INLINE_NODE,
  INLINE_REMOVE,
  onlyInline,
} from "./composer/inlineNode";
import { inlineCaretPlugin } from "./composer/inlineCaret";
import { followActionsWidth, flashThumbOnLength } from "./composerScrollLane";
import { followTextCenter } from "./composerTextCenter";
import { caretInView } from "./composer/caretInView";
import { frameCaretScroll } from "./composer/frameCaretScroll";
import { fieldGrowth } from "./composer/fieldGrowth";
import { commandEdit, setSlashNames, slashTokensPlugin, slashTriggerAt } from "./composer/slashTokens";
import {
  emojiEdit,
  emojiTextBefore,
  emojiTriggerAt,
  mentionTriggerAt,
  type MentionTrigger,
} from "./composer/emojiTokens";
import type { EmojiTrigger } from "./emojiShortcodes";
import { deeplinkTokensPlugin } from "./composer/deeplinkTokens";
import { spacedAfterDeeplink } from "./composer/deeplinks";
import { deeplinkTitlesPlugin, type DeeplinkTitles } from "./composer/deeplinkTitles";
import { mentionChipsPlugin } from "./composer/mentionChips";
import { CMUX_LINK_ICONS, knownCmuxLink, subscribeCmuxLinks } from "./chips/cmuxLinkResolve";
import { agentMaskUrl } from "../shared/agentBrandMask";
import { iconMaskUrl } from "./icons/iconMask";
import { toolOfHref, TOOL_MENTIONS } from "./toolMentions";
import { loadToolMentionTiles } from "./toolMentionTileStore";
import { subscribeLanguage, translate } from "./i18n";
import { subscribeIconFamily } from "./icons/iconPack";
import { cmuxLinkLook } from "./chips/cmuxLinkLook.experiment";
import { experimentArm } from "../../experiments/experiment";
import type { SlashNames, SlashTrigger } from "./slashCommands";
import {
  MINIMAL_SCROLLER_ATTRIBUTE,
  SETTLING_SCROLLER_ATTRIBUTE,
  SHOWN_SCROLLER_ATTRIBUTE,
  followShownScrollerFade,
} from "../../scrollers";
import {
  Editor,
  defaultValueCtx,
  editorViewCtx,
  editorViewOptionsCtx,
  parserCtx,
  remarkCtx,
  remarkStringifyOptionsCtx,
  rootCtx,
  serializerCtx,
} from "@milkdown/kit/core";
import { gfm } from "@milkdown/kit/preset/gfm";
// The commonmark preset with its heading id and list order syncs walking only the edited blocks, not
// the whole draft on every key (goal typing-latency); the Markdown viewer's editor runs the same.
import { boundedCommonmark } from "../../pages/markdown/commonmarkSync";
import { history } from "@milkdown/kit/plugin/history";
import { clipboard } from "@milkdown/kit/plugin/clipboard";
import { baseKeymap, chainCommands, lift, selectAll } from "@milkdown/kit/prose/commands";
import { closeHistory, redo, redoDepth, undo, undoDepth } from "@milkdown/kit/prose/history";
import { undoInputRule } from "@milkdown/kit/prose/inputrules";
import { keymap } from "@milkdown/kit/prose/keymap";
import { liftListItem, splitListItem } from "@milkdown/kit/prose/schema-list";
import { EditorState, Plugin, Selection, TextSelection, type Transaction } from "@milkdown/kit/prose/state";
import { Fragment, type Node as ProseNode, type NodeType, type ResolvedPos, Slice } from "@milkdown/kit/prose/model";
import type { EditorView } from "@milkdown/kit/prose/view";
import {
  ResizableTableView,
  runTableAction,
  selectTableCellForTarget,
  tableClipboard,
  tableDragOutPlugin,
  tableKeyDown,
  tableTextSelectPlugin,
  type TableAction,
  type TableEditCapabilities,
  type TablePointerTarget,
} from "../../pages/markdown/tables";
import * as proseView from "@milkdown/kit/prose/view";
import type { RemarkParser } from "@milkdown/kit/transformer";
import { $prose } from "@milkdown/kit/utils";
import { FADE_BAND_PX, readDomSelection } from "./markdownFieldModel";
import { blockwiseMarkdown } from "./blockwiseMarkdown";
import { plainDocAgentText } from "./composer/plainDocAgentText";
import { draftFoot } from "./draftFoot.experiment";
import { focusRoute } from "../../ui/focusRoute";

/// Names for the draft's known cmux links (composer/deeplinkTitles.ts) in the sent message's look
/// (chips/cmuxLinkLook.experiment.ts); none in the `link` arm.
function draftLinkTitles(): DeeplinkTitles {
  const look = experimentArm(cmuxLinkLook);
  return {
    // A built-in tool's word (`@computer-use`) is its name and icon badge in every look, `link` too.
    known: (href) => {
      const tool = toolOfHref(href);
      if (tool) return { kind: "chat", title: translate(tool.label), tool: tool.icon };
      return look === "link" ? undefined : knownCmuxLink(href);
    },
    // The page's icon family too: a pooled page learns it when claimed.
    subscribe: (listener) => {
      const offLinks = subscribeCmuxLinks(listener);
      const offFamily = subscribeIconFamily(listener);
      // A language change redraws a tool badge's name.
      const offLanguage = subscribeLanguage(listener);
      return () => {
        offLinks();
        offFamily();
        offLanguage();
      };
    },
    label: (info) => (look === "icon-title-host" && info.host ? `${info.title} · ${info.host}` : info.title),
    // The sent chip's kind icon (chips/CmuxLinkChip.tsx), in looks that draw one.
    icon: (info) =>
      info.tool
        ? iconMaskUrl(info.tool)
        : look === "kind-title"
          ? undefined
          : ((info.kind === "chat" ? agentMaskUrl(info.harness) : undefined) ??
            iconMaskUrl(CMUX_LINK_ICONS[info.kind])),
    image: (info) => {
      if (!info.tool) return undefined;
      const tile = TOOL_MENTIONS.find((tool) => tool.icon === info.tool)?.image;
      if (!tile) void loadToolMentionTiles().catch(() => undefined);
      return tile;
    },
  };
}

/// What the composer drives the field with instead of a textarea's DOM API.
export type MarkdownFieldHandle = {
  focus(): void;
  /// Puts the caret `offset` characters into the first paragraph.
  /// Moves the caret to a plain-text offset without mutating document content.
  setCaret(offset: number): void;
  /// Sets the plain-text selection span and direction without mutating content or firing `onChange`.
  setSelection(
    selectionStart: number,
    selectionEnd: number,
    selectionDirection?: "forward" | "backward" | "none",
  ): void;
  /// The prompt as markdown, as the field holds it now.
  value(): string;
  /// The caret's offset in the first paragraph.
  caret(): number;
  /// Replaces the prompt as typing would (`onChange` fires). False if the editor is not made yet:
  /// nothing changed, so set the field's `value` instead.
  type(markdown: string): boolean;
  /// Appends a reply quote after the draft regardless of selection; leaves a reply paragraph.
  quoteReply(markdown: string): boolean;
  /// The prompt as plain text (blocks joined by newlines) plus selection offsets, for dictation.
  text(): PlainPrompt;
  /// Whether Backspace would do nothing: empty caret at the start of a plain first paragraph
  /// (a heading, list item or quote there lifts itself).
  atStart(): boolean;
  /// Whether the caret is on the first ("up") or last ("down") visual line, so ↑/↓ has nowhere to
  /// go. True before the editor is made.
  caretOnEdgeLine(direction: "up" | "down"): boolean;
  /// Rewrites the plain text to `value` as one undoable edit of the changed span, then selects
  /// `selectionStart...selectionEnd` honoring `selectionDirection` (`"backward"` puts anchor at end);
  /// fires `onChange`.
  writeText(
    value: string,
    selectionStart: number,
    selectionEnd: number,
    selectionDirection?: "forward" | "backward" | "none",
  ): void;
  /// Whether the prompt has focus.
  focused(): boolean;
  /// The field's element, through which composition events pass.
  element(): HTMLElement | null;
  /// The prompt as plain text (no Markdown markers), blocks joined by newlines.
  plainText(): string;
  /// Inserts `text` at the caret as typing would, via `onBeforeInput` first (tests, automation).
  insertTyped(text: string): void;
  /// Pastes `text` as the clipboard would, via `onBeforeInput` first.
  pasteText(text: string): void;
  /// Paste as Plain Text is starting (menu; ⌘⇧V): goes in as plain lines, never rich blocks.
  plainPaste(): void;
  /// Replaces the prompt without reporting a user edit (new tab adopted, chat sent).
  reset(markdown?: string): void;
  /// `markdown` (the field's value) as the agent gets it: typed characters, with markdown syntax
  /// only where the field formatted it.
  agentText(markdown: string): string;
  /// Applies or removes a Markdown format at the selection (a surface's format toolbar).
  format(format: MarkdownFormat, href?: string): void;
  /// The formats active at the selection, for the toolbar's pressed states.
  formats(): Set<MarkdownFormat>;
  /// The field's own history (context menu Undo/Redo): whether undo/redo exist, their depths, and
  /// doing them.
  history(): { undo: boolean; redo: boolean; depth: number; redoDepth: number };
  undo(): void;
  redo(): void;
  /// Ends the current undo step so the next typing is its own (a surface edit went in between).
  closeHistory(): void;
  /// Selects the whole prompt (context menu Select All).
  selectAll(): void;
  /// Inserts `text` at the selection like a plain paste, with no surface rule run
  /// (composer/composerCopy.ts).
  insertText(text: string): void;
  /// Places attachments `ids` at the caret (composer/inlineNode.ts); false where they cannot go
  /// (code block, no editor yet). `replace`: a paste or drop takes the selection's place. `at`
  /// "start": first line that can hold them, selection kept; "restore": there, with no undo step
  /// (inlineNode.ts `insertInline`).
  insertInline(ids: readonly string[], replace?: boolean, at?: InlinePlace): boolean;
  /// Takes attachment `id` out of the text; `caret`, the caret goes where it was.
  removeInline(id: string, caret?: boolean): void;
  /// Orders the placed attachments by `ids`, keeping each place in the text.
  orderInline(ids: readonly string[]): void;
  /// Ids of placed attachments, from nodes alone (token-shaped text is text), in order, once each;
  /// undefined before the editor is made.
  inlineIds(): string[] | undefined;
  /// Writes `/name ` (or an extension command's `insert`) over the `/word` ending at the caret
  /// (composer/slashTokens.ts) as one undoable edit; false with no such word or no editor.
  insertCommand(name: string, insert?: string): boolean;
  /// The caret's line up to the caret (composer/emojiTokens.ts `emojiTextBefore`: code and
  /// attachments masked); undefined with a selection, in code, or before the editor is made.
  textBeforeCaret(): string | undefined;
  /// Writes `insert` over the `back` characters before the caret as its own undo step, caret after
  /// it (and after one space with `space`); false with a selection or no editor.
  replaceBeforeCaret(back: number, insert: string, space?: boolean): boolean;
  /// Types `typed` as a key would (own undo step), then writes `insert` over it and the `back`
  /// characters before as the next step, so ⌘Z restores `typed` (the `:` closing a `:shortcode:`).
  /// False with a selection or no editor.
  typeThenReplace(typed: string, back: number, insert: string): boolean;
  /// The `@word` letters between its `@` and the caret, read in the caret's text block. Undefined:
  /// none (a selection, code).
  mentionWord(): string | undefined;
  /// Writes `text` over the whole `@word` at the caret, letters after it too, as one undoable edit;
  /// false with no such word or no editor.
  insertMention(text: string): boolean;
  /// Table edit capabilities at the current selection (or at a right-clicked target, selecting that
  /// cell unless the selection already covers it). Null outside a table.
  tableCapabilities(at?: TablePointerTarget): TableEditCapabilities | null;
  /// Runs a GFM-safe table edit on the active table selection (context menu).
  runTableAction(action: TableAction): boolean;
};

export type PlainPrompt = { value: string; selectionStart: number; selectionEnd: number };

/// The field's handle, also on its element as `acpmuxMarkdownField` for tests and tools.
export type MarkdownFieldElement = HTMLDivElement & { acpmuxMarkdownField?: MarkdownFieldHandle };

export type MarkdownFieldProps = {
  /// The prompt as markdown. A value the field did not emit (cleared after send, written by a
  /// menu command) replaces the document.
  value: string;
  /// The new markdown and the caret's offset in the first paragraph (`/` commands: `onSlash`).
  onChange(markdown: string, caret: number): void;
  onCaret?(caret: number): void;
  /// Runs before the editor's keys; preventDefault stops the editor handling the key.
  onKeyDown?(event: KeyboardEvent): void;
  onCompositionChange?(composing: boolean): void;
  /// Text before the editor inserts it, with whether the prompt was empty, an IME composition runs,
  /// and it is a paste (`data` is then the clipboard's plain text). True consumes it (the new tab's
  /// "!" rule converts the tab; the composer makes a huge paste a chip).
  onBeforeInput?(data: string, state: { empty: boolean; composing: boolean; paste: boolean }): boolean;
  /// Enter (`cmd` for Cmd-Enter) that `onKeyDown` did not take; unset, Enter is the editor's.
  onSubmit?(markdown: string, modifiers: { cmd: boolean }): void;
  /// A paragraph or line the browser inserts on its own, not from a handled key: the Return an input
  /// method or Dictation passes on (keyCode 229, left to it by every handler), or a 229 Return once
  /// no composition runs or just ended. Set, the field never adds the line and this runs instead.
  onReturnInput?(): void;
  /// The user's first edit (the new tab's `newTab.touched`).
  onFirstInput?(): void;
  /// The editor is made, once per field: handle methods act from here on, the value so far is its
  /// document, placed attachments are nodes. Runs in the same task that sets `editor.current` and
  /// `view.current`, before COMPOSER_READY_EVENT.
  onReady?(): void;
  /// Quotes `quoteReply` took before the editor was made, if the field goes first: never placed,
  /// so the owner keeps them for the next field (none dropped).
  onUnplacedQuotes?(quotes: string[]): void;
  /// The element each placed attachment draws its chip into, by id, as they change. Only a field
  /// given this at creation has placed attachments (composer/inlineNode.ts); others keep every
  /// U+FFFC as text and paste plain text.
  onInlineViews?(views: ReadonlyMap<string, HTMLElement>): void;
  /// Whether `id` is a composer attachment: tokens are read against it (composer/inlineNode.ts
  /// InlineKnown), so a user-written U+FFFC stays text. Read when tokens become nodes (editor made,
  /// outside value, `type`); unset, every token-shaped run is an attachment.
  isInlineAttachment?(id: string): boolean;
  /// Placed attachment nodes are hidden (Settings' strip view): Backspace and Delete skip them
  /// (composer/inlineNode.ts hiddenDelete), so no key removes an unseen picture.
  inlineHidden?: boolean;
  /// A copy or cut (Cmd-C, Cmd-X, menu): text runs and placed attachments in order, the field's
  /// copy text, and whether it holds the whole draft. True when the surface wrote the pasteboard;
  /// the field then removes a cut's selection. `commitCut` deletes the captured selection after an
  /// async copy commits; `"pending"` leaves the draft untouched until it succeeds. `writeHtml` puts
  /// HTML beside the text in the copy event itself, on the pasteboard at once (composerCopy.ts
  /// `immediateCopyHtml`).
  onCopy?(
    copy: { parts: SelectionPart[]; text: string; whole: boolean },
    cut: boolean,
    commitCut: () => boolean,
    writeHtml: (html: string) => void,
  ): boolean | "pending";
  /// Whether the selection holds the whole draft (Select All), as it changes, so the surface marks
  /// its other shown parts (strip attachments) selected too.
  onWholeSelection?(whole: boolean): void;
  /// A paste before the field reads it: true when the surface put it in itself.
  onPasteFirst?(event: ClipboardEvent): boolean;
  /// The surface's own key handling, run before the editor's keys (omnibar word rules).
  plugins?: Plugin[];
  /// Command names a `/name` word draws blue for (slashCommands.ts `slashNames`); unset, none.
  slashNames?: SlashNames;
  /// The `/word` the caret ends, as it changes (undefined: none), for the `/` menu.
  onSlash?(trigger: SlashTrigger | undefined): void;
  /// The `:shortcode` or emoticon the caret ends, on any line, as it changes (undefined: none), for
  /// the emoji menu (composer/emojiTokens.ts).
  onEmoji?(trigger: EmojiTrigger | undefined): void;
  /// The `@word` the caret ends, on any line, as it changes (undefined: none), for the @ menu.
  onMention?(trigger: MentionTrigger | undefined): void;
  /// A paste's text before insertion (the composer writes `:shortcode:`s as emoji).
  transformPaste?(text: string): string;
  /// Shift-Enter adds a line (default true).
  multiline?: boolean;
  /// Commands keep literal characters: no Markdown input rules or shortcuts.
  literal?: boolean;
  /// Types unformatted but keeps the attachment-aware clipboard/drop paths.
  plainInput?: boolean;
  placeholder?: string;
  /// A muted keycap after the placeholder naming the key that takes it (the composer's "Tab").
  placeholderKey?: string;
  className?: string;
  /// Attributes for the editable element (aria-label, role=combobox, aria-expanded...).
  attributes?: Record<string, string | undefined>;
  /// Whose selection the field keeps for a focus with no click (the composer's chat session): one
  /// kept under a key never returns under another, even over the same text.
  selectionKey?: string;
};

/// Streaming updates replace the composer's snapshot while the prompt is unchanged. Rebuilding
/// the React subtree per token would compete with keys for the main thread, since the editor
/// keeps its own ProseMirror view. Callbacks live in `latest` below, so callers can update refs
/// without making the editor reconcile.
function sameMarkdownFieldAttributes(
  left: MarkdownFieldProps["attributes"],
  right: MarkdownFieldProps["attributes"],
): boolean {
  if (left === right) return true;
  let leftCount = 0;
  if (left) {
    for (const key in left) {
      if (!Object.hasOwn(left, key)) continue;
      leftCount += 1;
      if (!right || !Object.hasOwn(right, key) || left[key] !== right[key]) return false;
    }
  }
  let rightCount = 0;
  if (right) {
    for (const key in right) {
      if (Object.hasOwn(right, key)) rightCount += 1;
    }
  }
  return leftCount === rightCount;
}

function sameMarkdownFieldProps(previous: MarkdownFieldProps, next: MarkdownFieldProps): boolean {
  return (
    previous.value === next.value &&
    previous.multiline === next.multiline &&
    previous.literal === next.literal &&
    previous.plainInput === next.plainInput &&
    previous.placeholder === next.placeholder &&
    previous.placeholderKey === next.placeholderKey &&
    previous.className === next.className &&
    previous.selectionKey === next.selectionKey &&
    previous.onChange === next.onChange &&
    previous.onCaret === next.onCaret &&
    previous.onKeyDown === next.onKeyDown &&
    previous.onCompositionChange === next.onCompositionChange &&
    previous.onBeforeInput === next.onBeforeInput &&
    previous.onSubmit === next.onSubmit &&
    previous.onReturnInput === next.onReturnInput &&
    previous.onFirstInput === next.onFirstInput &&
    previous.onReady === next.onReady &&
    previous.onUnplacedQuotes === next.onUnplacedQuotes &&
    previous.onInlineViews === next.onInlineViews &&
    previous.isInlineAttachment === next.isInlineAttachment &&
    previous.inlineHidden === next.inlineHidden &&
    previous.onCopy === next.onCopy &&
    previous.onWholeSelection === next.onWholeSelection &&
    previous.onPasteFirst === next.onPasteFirst &&
    previous.plugins === next.plugins &&
    previous.slashNames === next.slashNames &&
    previous.onSlash === next.onSlash &&
    previous.onEmoji === next.onEmoji &&
    previous.onMention === next.onMention &&
    previous.transformPaste === next.transformPaste &&
    sameMarkdownFieldAttributes(previous.attributes, next.attributes)
  );
}

/// No command words: a field with no `/` commands colours nothing.
const NO_SLASH_NAMES: SlashNames = { leading: new Set(), anywhere: new Set() };

/** `tr` with only the differing part of its document replaced by `next`'s, so a selection outside
 * it maps through unchanged (a whole-document replace moved it to the end). */
export function replaceChanged(tr: Transaction, next: ProseNode): Transaction {
  const { doc } = tr;
  const start = doc.content.findDiffStart(next.content);
  if (start === null) return tr;
  const end = doc.content.findDiffEnd(next.content);
  if (!end) return tr;
  let { a, b } = end;
  // A repeated run makes the ends cross: move both past the start.
  const overlap = start - Math.min(a, b);
  if (overlap > 0) {
    a += overlap;
    b += overlap;
  }
  return tr.replace(start, a, next.slice(start, b));
}

/** Markdown without the serializer's trailing newline; empty for an empty document. Milkdown
 * writes an empty paragraph as `<br />`; leading/trailing empty lines are not part of it. */
const clean = (markdown: string) =>
  markdown
    .replace(/\n+$/, "")
    .replace(/^\u200b$/, "")
    .replace(/(^|\n\n)<br \/>(?=\n\n|$)/g, "$1")
    .replace(/^\n+|\n+$/g, "");

/** Trailing spaces: markdown drops them, but "/review " needs its space. */
const trailingSpaces = (view: EditorView) => /[ \t]+$/.exec(view.state.doc.lastChild?.textContent ?? "")?.[0] ?? "";

/// Whether pasted HTML holds an <img> with a `data:` source.
const htmlHasDataImage = (html: string) => /<img\b[^<>]*\ssrc\s*=\s*["']?\s*data:/i.test(html);

/** Text copied as Milkdown markdown (before plain-text copy) wrote a blank line as a `<br />`
 * line between blank lines: that placeholder is a blank line. Other characters, a pasted `<br>`
 * included, stay. */
const withoutBreakPlaceholders = (text: string) =>
  text
    .replace(/\r\n?/g, "\n")
    .replace(/\n\n<br \/>(?=\n\n)/g, "")
    .replace(/^<br \/>\n\n/, "\n")
    .replace(/\n\n<br \/>\n?$/, "\n");

/** Plain text as one paragraph: newlines are line breaks, a blank line two. A paste is never
 * parsed as markdown or HTML. */
function plainFragment(view: EditorView, text: string): Fragment {
  const { schema } = view.state;
  const hardbreak = schema.nodes.hardbreak;
  const nodes: ProseNode[] = [];
  text.split("\n").forEach((line, index) => {
    if (index > 0) nodes.push(hardbreak ? hardbreak.create() : schema.text(" "));
    if (line) nodes.push(schema.text(line));
  });
  return Fragment.from(nodes);
}

/** Inserts `text` at the selection as plain lines (`plainFragment`), caret after. */
function insertPlain(view: EditorView, text: string) {
  const { from, to, $from } = view.state.selection;
  // In a code block a newline is a newline.
  if ($from.parent.type.spec.code) {
    view.dispatch(view.state.tr.insertText(text, from, to).scrollIntoView());
    return;
  }
  const fragment = plainFragment(view, text);
  const tr = view.state.tr.replaceWith(from, to, fragment);
  tr.setSelection(TextSelection.near(tr.doc.resolve(tr.mapping.map(to))));
  view.dispatch(tr.scrollIntoView());
}

/** After a paste from `from` ending in a cmux deeplink (`spacedAfterDeeplink`), adds a space at
 * the caret so the next key does not run into the chip. Read from the draft, not the paste, so a
 * Markdown paste gets it too; a link begun before the paste is left whole. Not in code; an
 * attachment after the caret is no space, a line break is. The space carries no mark, so the
 * link's mark does not take it in. */
function spaceAfterPastedLink(view: EditorView, from: number) {
  const { empty, $head } = view.state.selection;
  if (!empty || $head.parent.type.spec.code) return;
  const leaf = (node: ProseNode) => (node.type.name === "hardbreak" ? "\n" : "\uFFFC");
  const before = $head.parent.textBetween(0, $head.parentOffset, undefined, leaf);
  const after = $head.nodeAfter;
  const next = after?.isText ? after.text!.charAt(0) : after?.type.name === "hardbreak" ? "\n" : "";
  if (spacedAfterDeeplink(before, next, Math.max(0, from - $head.start())) === before) return;
  view.dispatch(view.state.tr.insert($head.pos, view.state.schema.text(" ")).scrollIntoView());
}

/** Ends the current undo group: the next edit starts its own. */
function endUndoStep(view: EditorView) {
  if (!view.isDestroyed) view.dispatch(closeHistory(view.state.tr));
}

/** The paste whose edits are one undo step (`beginPasteStep`), and the timer that ends it. */
type PasteStep = { event: Event | undefined; timer: ReturnType<typeof setTimeout> | undefined };

/** A paste as its own undo step (https://github.com/manaflow-ai/cmux/issues/49644): three pasted
 * screenshots went out on one ⌘Z because history joins adjacent edits within its group delay.
 * The group ends before the paste and when its event is done. Every edit for `event` (ProseMirror's
 * insert, the composer's document listener placing attachments) joins the step. It ends on a timer,
 * a task later, not in a microtask, which a browser runs between native listeners (Greptile review).
 * A key (`endPasteStep`) or another paste ends it sooner. `joins` set: the paste replaces a chip
 * just taken out (Edit in Prompt) and joins that removal's step, so one undo restores the chip. */
function beginPasteStep(view: EditorView, step: PasteStep, event: Event, joins: { current: boolean }) {
  if (step.event === event) return;
  if (joins.current) {
    // The chip taken out for this paste stays in its step, even when this paste starts inside another's
    // (`pasteText`'s event inside the person's). Ending the outer step split them: ⌘Z removed the text
    // and left the chip gone (composer-paste-again.test.tsx).
    joins.current = false;
    clearTimeout(step.timer);
  } else {
    if (step.event) endPasteStep(view, step);
    endUndoStep(view);
  }
  step.event = event;
  step.timer = setTimeout(() => endPasteStep(view, step), 0);
}

function endPasteStep(view: EditorView, step: PasteStep) {
  if (!step.event) return;
  step.event = undefined;
  clearTimeout(step.timer);
  step.timer = undefined;
  endUndoStep(view);
}

function insertPasted(view: EditorView, text: string) {
  const { from } = view.state.selection;
  insertPlain(view, text);
  spaceAfterPastedLink(view, from);
}

/** Each newline in `fragment`'s text outside code becomes a line break, as a plain paste does
 * (`plainFragment`); Markdown would join the lines. */
function withLineBreaks(fragment: Fragment, view: EditorView): Fragment {
  const { schema } = view.state;
  const hardbreak = schema.nodes.hardbreak;
  if (!hardbreak) return fragment;
  const nodes: ProseNode[] = [];
  fragment.forEach((node) => {
    if (node.isText && node.text?.includes("\n"))
      node.text.split("\n").forEach((line, index) => {
        if (index > 0) nodes.push(hardbreak.create());
        if (line) nodes.push(schema.text(line, node.marks));
      });
    else if (node.isLeaf || node.type.spec.code) nodes.push(node);
    else nodes.push(node.copy(withLineBreaks(node.content, view)));
  });
  return Fragment.from(nodes);
}

/** A paste as Markdown when it has blocks to draw (Leo, 2026-11-05: "we don't even render bullet
 * points properly in our thing when we're pasting that stuff in"): HTML with lists, headings,
 * quotes or tables, or plain text that is Markdown with a list or fenced code (Claude's and
 * ChatGPT's Copy). Else undefined: it goes in as plain lines. */
function richPasteMarkdown(data: DataTransfer): string | undefined {
  // A copy with a picture (image Markdown in text, an <img> in HTML) goes the plain path and image
  // intake: the rich path has no place for it and would drop it.
  const html = data.getData("text/html");
  if (/<img\b/i.test(html) || /!\[[^\]\n]*\]\([^)\s]+[^)]*\)/.test(data.getData("text/plain"))) return undefined;
  if (html && htmlHasBlocks(html)) return htmlMarkdown(html, { escape: true }) || undefined;
  const text = withoutBreakPlaceholders(data.getData("text/plain"));
  return looksLikeMarkdown(text) ? text : undefined;
}

/** The copy's text/plain: lines as the field shows them (empty paragraph a blank line), with no
 * markdown escapes or `<br />` placeholders. */
const copiedText = (slice: Slice) => slice.content.textBetween(0, slice.content.size, "\n");

/// How long after a focus with no click the browser's caret placement is overruled; a caret at the
/// field's very start stays overruled until a key, click or edit comes (see `keepCaret`).
const KEEP_CARET_MS = 100;
/// How soon after `compositionend` a keyCode-229 Return is the commit key (WebKit sends it after
/// the event); same window as ProseMirror's Safari guard.
const COMMIT_RETURN_MS = 500;
/// How long a composition goes with no sign of life (no composition event, input method key or
/// composing input) before a line break input with no key behind it (Dictation's "new paragraph")
/// reads it as lost. An input method's own paragraph input comes right after its key.
const LOST_COMPOSITION_MS = 1_000;

/// ProseMirror's after-composition guard (prosemirror-view 1.42 `inOrNearComposition`: on WebKit it
/// drops any key within 500 ms of a composition's end), spent as ProseMirror spends it, for a key
/// that is the person's and not the input method's.
function spendCompositionGuard(view: EditorView) {
  const input = (view as unknown as { input?: { compositionEndedAt?: number } }).input;
  if (input) input.compositionEndedAt = -2e8;
}

/// ProseMirror's own end of a composition (exported for this, untyped): it reads the DOM's text and
/// selection back and drops the composition's nodes, with no `compositionend` sent to anyone.
const endProseComposition = (proseView as unknown as { __endComposition?: (view: EditorView) => boolean })
  .__endComposition;
const isReturnKey = (event: KeyboardEvent) =>
  event.key === "Enter" || event.code === "Enter" || event.code === "NumpadEnter";

/** The document as the prompt's markdown, keeping spaces typed at its end and the empty reply
 * paragraph needed on restore. With placed attachments, the person's own token-like text is escaped
 * (composer/inlineNode.ts withTextMarksEscaped): only nodes write tokens. */
function promptMarkdown(editor: Editor | undefined, view: EditorView, inline: boolean): string {
  const serialize = editor?.action((ctx) => ctx.get(serializerCtx));
  const markdown = clean(serialize ? blockwiseMarkdown(view.state.doc, serialize, inline) : "");
  const { doc, schema } = view.state;
  // The serializer omits the empty typing paragraph Quote in Reply leaves after its block. Keep that
  // boundary in the value: setDocument recreates it from the blank line, so a remount's caret stays
  // below the quote. Ordinary drafts stay trimmed.
  if (
    markdown &&
    doc.childCount > 1 &&
    doc.lastChild?.type === schema.nodes.paragraph &&
    !doc.lastChild.content.size &&
    doc.child(doc.childCount - 2).type !== schema.nodes.paragraph
  )
    return markdown + "\n\n";
  const tail = trailingSpaces(view);
  return tail && !markdown.endsWith(tail) ? markdown + tail : markdown;
}

type MdNode = { type: string; value?: string; url?: string; children?: MdNode[] };

/** A link GFM made from a bare URL: its text is the URL as written. */
const bareLinkText = (node: MdNode) => {
  const only = node.children?.length === 1 ? node.children[0] : undefined;
  const value = only?.type === "text" ? only.value : undefined;
  if (value === undefined || !node.url) return undefined;
  return [value, `http://${value}`, `mailto:${value}`].includes(node.url) ? value : undefined;
};

/** Text and GFM bare-URL links as raw nodes, written unescaped. A line break (pasted or
 * Shift-Return) stays a newline, not markdown's `\\` hard break. */
function dataTransferHasFiles(data: DataTransfer): boolean {
  const types = data.types;
  for (let i = 0; i < types.length; i++) {
    if (types[i] === "Files") return true;
  }
  return false;
}

function fileListHasImage(files: FileList): boolean {
  for (let i = 0; i < files.length; i++) {
    if (files[i]?.type.startsWith("image/")) return true;
  }
  return false;
}

function asWritten(node: MdNode): MdNode {
  if (node.type === "text") return { type: "html", value: node.value ?? "" };
  if (node.type === "break") return { type: "html", value: "\n" };
  if (node.type === "link") {
    const bare = bareLinkText(node);
    if (bare !== undefined) return { type: "html", value: bare };
  }
  if (!node.children) return node;
  // One raw node per run: the serializer turns a newline before a raw node into a space.
  const children: MdNode[] = [];
  for (let i = 0; i < node.children.length; i++) {
    const child = asWritten(node.children[i]!);
    const last = children.at(-1);
    if (child.type === "html" && last?.type === "html")
      children[children.length - 1] = { ...last, value: `${last.value}${child.value}` };
    else children.push(child);
  }
  return { ...node, children };
}

/** The field's markdown with text as typed. The field's value escapes text (`\\[`, `http\\:`,
 * `\\*`) so it reads back identically; the agent gets the typed characters, and formatted nodes keep
 * their markdown syntax. */
function typedText(remark: RemarkParser, markdown: string): string {
  if (!markdown) return "";
  // ProseMirror has no reference-definition node, so a serialized paragraph that looks like one is
  // literal text; protect it before inline-links can remove it on this second parse.
  const parsed = remark.parse(markdown);
  const safe = escapeDefinitions(markdown, parsed as unknown as MdNode);
  const tree = remark.runSync(safe === markdown ? parsed : remark.parse(safe), safe) as unknown as MdNode;
  return clean(String(remark.stringify(asWritten(tree) as unknown as Parameters<RemarkParser["stringify"]>[0])));
}

/** Whether the document holds any draft content (text, inline attachment chip, or quote block);
 * stops at the first match, where `textContent` would join a long prompt's every character per key. */
function hasDraftContent(doc: ProseNode): boolean {
  let found = false;
  doc.descendants((node) => {
    if (found) return false;
    if ((node.isText && node.text) || node.type.name === INLINE_NODE || node.type.name === "blockquote") {
      found = true;
    }
    return !found;
  });
  return found;
}

/** The caret's offset inside the first paragraph, else past its end. */
/// Brings a selection the browser changed on its own (not yet told by a selectionchange) into the
/// editor's state, as ProseMirror's DOM observer would at that event. Its observer is not public API.

function inlineTextLength(block: ProseNode, to: number, leafTextLength: number | undefined): number {
  let length = 0;
  let pos = 0;
  for (let index = 0; index < block.childCount && pos < to; index += 1) {
    const child = block.child(index);
    const end = pos + child.nodeSize;
    if (child.isText) length += Math.min(end, to) - pos;
    else if (end <= to)
      length += leafTextLength ?? (child.type.spec.leafText ? child.type.spec.leafText(child).length : 0);
    pos = end;
  }
  return length;
}

function caretOf(view: EditorView): number {
  const { selection, doc } = view.state;
  const first = doc.firstChild;
  if (!first) return 0;
  const start = 1;
  const end = start + first.content.size;
  if (selection.from < start || selection.from > end)
    return (first.isTextblock ? inlineTextLength(first, first.content.size, undefined) : first.textContent.length) + 1;
  if (first.isTextblock) return inlineTextLength(first, selection.from - start, 1);
  return doc.textBetween(start, selection.from, "\n", "\n").length;
}

/// How far from the caret an `@word` is read: a longer word is no mention.
const MENTION_WORD_MAX = 256;

/// The `@word` at the caret, in its text block: document span (`@` to word end after the caret),
/// letters typed before the caret, and whether a space or tab follows. An `@` inside a word (email)
/// or in code is not one.
function mentionAround(state: EditorState): { from: number; to: number; query: string; spaced: boolean } | undefined {
  const { selection } = state;
  if (!selection.empty) return undefined;
  const { $from } = selection;
  const block = $from.parent;
  if (!block.isTextblock || block.type.spec.code) return undefined;
  if ($from.marks().some((mark) => mark.type.spec.code)) return undefined;
  // A leaf counts as one place: a line break or attachment ends a word.
  const leaf = (node: ProseNode) => (node.type.name === "hardbreak" ? "\n" : "\uFFFC");
  const offset = $from.parentOffset;
  const lo = Math.max(0, offset - MENTION_WORD_MAX);
  const found = /(^|\s)@([^\s@\uFFFC]*)$/.exec(block.textBetween(lo, offset, undefined, leaf));
  // Cut off mid-text, a match at the cut's start may end a longer word.
  if (!found || (lo > 0 && found.index === 0 && !found[1])) return undefined;
  const hi = Math.min(block.content.size, offset + MENTION_WORD_MAX + 1);
  const after = block.textBetween(offset, hi, undefined, leaf);
  // The word ends at punctuation that ends a mention (`@bro|, please`); a `.` stays part of it (file
  // names), but a trailing `.` is the sentence's (`@bro|. Next`).
  const rest = /^[^\s@\uFFFC,;:!?)\]"'\u201D\u2019]*/.exec(after)![0].replace(/\.+$/, "");
  const query = found[2]!;
  return {
    from: $from.pos - query.length - 1,
    to: $from.pos + rest.length,
    query,
    spaced: /^[ \t]/.test(after.slice(rest.length)),
  };
}

/// The edit writing `text` over the `@word` at the caret (mentionAround), its own undo step, caret
/// after it: a line break in `text` is a hard break, and a trailing space replaces one that followed
/// the word. Undefined with no `@word`.
function mentionEdit(state: EditorState, text: string) {
  const word = mentionAround(state);
  if (!word) return undefined;
  const to = word.to + (word.spaced && /[ \t]$/.test(text) ? 1 : 0);
  const tr = closeHistory(state.tr);
  const hardbreak = state.schema.nodes.hardbreak;
  if (text.includes("\n") && hardbreak) {
    const nodes: ProseNode[] = [];
    let size = 0;
    let start = 0;
    let index = 0;
    while (true) {
      const nl = text.indexOf("\n", start);
      const line = nl === -1 ? text.slice(start) : text.slice(start, nl);
      if (index > 0) {
        const br = hardbreak.create();
        nodes.push(br);
        size += br.nodeSize;
      }
      if (line) {
        const tNode = state.schema.text(line);
        nodes.push(tNode);
        size += tNode.nodeSize;
      }
      if (nl === -1) break;
      start = nl + 1;
      index++;
    }
    tr.replaceWith(word.from, to, nodes);
    return tr.setSelection(TextSelection.create(tr.doc, word.from + size)).scrollIntoView();
  }
  tr.insertText(text, word.from, to);
  return tr.setSelection(TextSelection.create(tr.doc, word.from + text.length)).scrollIntoView();
}

/** The text before `pos`, blocks joined by newlines. */
const plainOffset = (doc: ProseNode, pos: number) => doc.textBetween(0, pos, "\n", "\n").length;

/** The position in a textblock where the plain text reaches `offset`. */
function plainPosition(doc: ProseNode, offset: number): number {
  let low = 0;
  let high = doc.content.size;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (plainOffset(doc, middle) >= offset) high = middle;
    else low = middle + 1;
  }
  const resolved = doc.resolve(low);
  return resolved.parent.inlineContent ? low : TextSelection.near(resolved, 1).from;
}

/// The same `/word` at the caret, or none both times. A function of its own: the React Compiler cannot
/// compile these optional reads inside the field.
function sameTrigger(next: SlashTrigger | undefined, told: SlashTrigger | undefined): boolean {
  return (
    next?.query === told?.query &&
    next?.length === told?.length &&
    next?.leading === told?.leading &&
    next?.mark === told?.mark
  );
}

/// The same emoji token at the caret, or none both times (`sameTrigger`'s reason).
function sameEmoji(next: EmojiTrigger | undefined, told: EmojiTrigger | undefined): boolean {
  return next?.start === told?.start && next?.token === told?.token;
}

/// The same `@word` at the caret, or none both times (`sameTrigger`'s reason).
function sameMention(next: MentionTrigger | undefined, told: MentionTrigger | undefined): boolean {
  return next?.start === told?.start && next?.query === told?.query;
}

/// Returns `data-ol-digits` ("2".."4") for an ordered list reaching 2+ digits, else undefined.
function orderedListDigitAttr(node: ProseNode): string | undefined {
  const start = typeof node.attrs.order === "number" && Number.isFinite(node.attrs.order) ? node.attrs.order : 1;
  const maxNumber = start + node.childCount - 1;
  return maxNumber >= 10 ? String(Math.min(String(maxNumber).length, 4)) : undefined;
}

/// Marks ordered lists reaching 2+ digits with `data-ol-digits` so CSS widens their gutter only when
/// needed (markdownField.css `--acpmux-ol-indent`), keeping single-digit lists compact. Walks only
/// blocks overlapping the transaction's changed span on each edit.
function orderedListDigitsPlugin(): Plugin {
  const collect = (doc: ProseNode, from: number, to: number, out: proseView.Decoration[]): boolean => {
    let sawList = false;
    doc.nodesBetween(from, to, (node, pos) => {
      if (node.isTextblock || node.isLeaf) return false;
      if (node.type.name === "ordered_list") {
        sawList = true;
        const digits = orderedListDigitAttr(node);
        if (digits)
          out.push(
            proseView.Decoration.node(pos, pos + node.nodeSize, { "data-ol-digits": digits }, { olDigits: digits }),
          );
      }
      return true;
    });
    return sawList;
  };
  return new Plugin({
    state: {
      init: (_, state) => {
        const decorations: proseView.Decoration[] = [];
        collect(state.doc, 0, state.doc.content.size, decorations);
        return decorations.length
          ? proseView.DecorationSet.create(state.doc, decorations)
          : proseView.DecorationSet.empty;
      },
      apply: (tr, prev) => {
        if (!tr.docChanged) return prev;
        let from = Infinity;
        let to = -Infinity;
        for (let i = 0; i < tr.mapping.maps.length; i++) {
          const map = tr.mapping.maps[i]!;
          const tail = tr.mapping.slice(i + 1);
          map.forEach((_oldStart, _oldEnd, newStart, newEnd) => {
            from = Math.min(from, tail.map(newStart, -1));
            to = Math.max(to, tail.map(newEnd, 1));
          });
        }
        const mapped = prev === proseView.DecorationSet.empty ? prev : prev.map(tr.mapping, tr.doc);
        if (from > to) return mapped;
        const lo = Math.max(0, Math.min(from, tr.doc.content.size));
        const hi = Math.max(lo, Math.min(to, tr.doc.content.size));
        const touched: proseView.Decoration[] = [];
        const sawList = collect(tr.doc, lo, hi, touched);
        const stale = mapped.find(lo, hi, (spec) => typeof spec.olDigits === "string");
        if (!sawList && !stale.length) return mapped;
        if (
          stale.length === touched.length &&
          stale.every(
            (existing, index) =>
              existing.from === touched[index]!.from &&
              existing.to === touched[index]!.to &&
              existing.spec.olDigits === touched[index]!.spec.olDigits,
          )
        )
          return mapped;
        return mapped.remove(stale).add(tr.doc, touched);
      },
    },
    props: {
      decorations(state) {
        return this.getState(state);
      },
    },
  });
}

/// Lifts a genuinely empty list item out of its list so Shift-Enter on an empty item exits the list
/// (or outdents one nested level) instead of falling through to `baseKeymap.Enter` inside the item.
function liftEmptyListItem(state: EditorState, dispatch?: EditorView["dispatch"]): boolean {
  const item = state.schema.nodes.list_item;
  if (!item) return false;
  const { selection } = state;
  if (!(selection instanceof TextSelection) || !selection.empty) return false;
  const { $from } = selection;
  if (
    $from.depth < 2 ||
    $from.parent.content.size !== 0 ||
    $from.index(-1) !== 0 ||
    $from.node(-1).type !== item ||
    $from.node(-1).childCount !== 1
  )
    return false;
  return liftListItem(item)(state, dispatch);
}

/// Finds the enclosing `table` ancestor depth at `$pos`, or -1 outside a table.
function tableDepthAt($pos: ResolvedPos, table: NodeType): number {
  for (let depth = $pos.depth; depth > 0; depth--) {
    if ($pos.node(depth).type === table) return depth;
  }
  return -1;
}

/// Exits a table into a paragraph below it so Shift-Return / Option-Return inside a pasted table
/// moves onto a new line (table cells hold a single paragraph, so `baseKeymap.Enter` cannot split
/// them and Milkdown's `hardbreakFilterPlugin` drops hardbreaks inside tables).
function exitTableLine(state: EditorState, dispatch?: EditorView["dispatch"]): boolean {
  const { table, paragraph } = state.schema.nodes;
  if (!table || !paragraph) return false;
  const { $head, $from } = state.selection;
  const headDepth = tableDepthAt($head, table);
  const $pos = headDepth >= 0 ? $head : $from;
  const tableDepth = headDepth >= 0 ? headDepth : tableDepthAt($from, table);
  if (tableDepth < 0) return false;
  const afterPos = $pos.after(tableDepth);
  const parent = $pos.node(tableDepth - 1);
  const indexAfter = $pos.indexAfter(tableDepth - 1);
  const nextSibling = indexAfter < parent.childCount ? parent.child(indexAfter) : null;
  if (nextSibling?.type === paragraph && nextSibling.content.size === 0) {
    if (dispatch) dispatch(state.tr.setSelection(TextSelection.create(state.doc, afterPos + 1)).scrollIntoView());
    return true;
  }
  if (!parent.canReplaceWith(indexAfter, indexAfter, paragraph)) return false;
  const empty = paragraph.createAndFill();
  if (!empty) return false;
  if (dispatch) {
    const tr = state.tr.insert(afterPos, empty);
    dispatch(tr.setSelection(TextSelection.create(tr.doc, afterPos + 1)).scrollIntoView());
  }
  return true;
}

/// Inserts a new line: splits a non-empty list item, lifts an empty one out of its list, runs
/// ProseMirror's base Enter command, or exits a table into a paragraph below it.
function splitOrLiftLine(state: EditorState, dispatch?: EditorView["dispatch"], editorView?: EditorView): boolean {
  const item = state.schema.nodes.list_item;
  const enter = baseKeymap.Enter!;
  return chainCommands(...(item ? [splitListItem(item), liftEmptyListItem, enter] : [enter]), exitTableLine)(
    state,
    dispatch,
    editorView,
  );
}

const plainEnter = chainCommands(baseKeymap.Enter!, exitTableLine);

/// The plain field's keys (`literal` / `plainInput`), in place of the rich keymap. Plain omnibar input
/// still needs the browser's editing shortcuts; the rich keymap that provides them is removed in plain
/// mode.
function literalKeymap(lines: { readonly current: boolean }): Plugin {
  return keymap({
    ...baseKeymap,
    "Mod-a": selectAll,
    "Shift-Enter": (state, dispatch, editorView) => !lines.current || plainEnter(state, dispatch, editorView),
    "Alt-Enter": (state, dispatch, editorView) => !lines.current || plainEnter(state, dispatch, editorView),
    "Mod-z": undo,
    "Shift-Mod-z": redo,
    "Mod-y": redo,
  });
}

/// The composer's prompt, edited inline as formatted markdown (spec S5, Milkdown): `**bold**`, a
/// backtick span, `- ` or a fence becomes the node, with no toolbar or syntax reveal. Enter is the
/// composer's (send or pick a command); Shift-Enter starts a new block or list item. Markdown goes
/// through `value` / `onChange`, so slash menu, mention and draft logic are unchanged.
const MarkdownFieldImpl = React.forwardRef<MarkdownFieldHandle, MarkdownFieldProps>(function MarkdownFieldImpl(
  {
    value,
    onChange,
    onCaret,
    onKeyDown,
    onCompositionChange,
    onBeforeInput,
    onSubmit,
    onReturnInput,
    onFirstInput,
    onReady,
    onUnplacedQuotes,
    onInlineViews,
    isInlineAttachment,
    inlineHidden,
    onCopy,
    onWholeSelection,
    onPasteFirst,
    plugins = [],
    slashNames,
    onSlash,
    onEmoji,
    onMention,
    transformPaste,
    multiline = true,
    literal = false,
    plainInput = false,
    placeholder,
    placeholderKey,
    className,
    attributes,
    selectionKey,
  },
  ref,
) {
  // Read once per field: an arm changes with a reload (gallery arm, debug key).
  const [footArm] = React.useState(() => experimentArm(draftFoot));
  const pendingQuotes = useRef<string[]>([]);
  const editor = useRef<Editor | undefined>(undefined);
  const view = useRef<EditorView | undefined>(undefined);
  /// Set while an outside value (setDocument) replaces the document: height changes at once (fieldGrowth.ts).
  const applyingValue = useRef(false);
  const remark = useRef<RemarkParser | undefined>(undefined);
  const literalNow = useRef(literal);
  // The paste event whose edits are one undo step now (`beginPasteStep`).
  /// The markdown this field reported through `onChange` that the `value` has not come back as yet.
  const echoes = useRef<EchoRing | null>(null);
  const pasteStep = useRef<PasteStep>({ event: undefined, timer: undefined });
  // Set when a chip's node went out for its replacement (`removeInline` with `caret`: Edit in Prompt,
  // Keep as .txt): the next insert joins that undo step, so undo restores the chip.
  const joinsStep = useRef(false);
  const plainInputNow = useRef(plainInput || literal);
  const richPlugins = useRef<readonly Plugin[]>([]);
  const lines = useRef(multiline);
  // Made the first time the field goes plain (literalKeymap): made during render, the field would read
  // a ref there and stay out of the React Compiler.
  const literalKeys = useRef<Plugin | undefined>(undefined);
  const configureLiteral = useCallback(() => {
    const current = view.current;
    if (!current || !richPlugins.current.length) return;
    // Removing the input-rule plugin also disables its compositionend handler; intercepting
    // handleTextInput alone lets IME commits rewrite a shell command.
    const plugins = plainInputNow.current
      ? [
          ...richPlugins.current.filter((plugin) => {
            // keymap() creates only props.handleKeyDown. A plugin that also owns views, state or transactions
            // is not a keymap: inlinePlugin needs its nodeViews, copy normalization and Backspace/Delete handler.
            const keymapOnly =
              plugin.props.handleKeyDown &&
              Object.keys(plugin.props).every((key) => key === "handleKeyDown") &&
              Object.keys(plugin.spec).every((key) => key === "props" || key === "key");
            return !plugin.spec.isInputRules && !keymapOnly;
          }),
          // Specialized handlers (such as deleting an adjacent attachment) run first.
          (literalKeys.current = literalKeys.current ?? literalKeymap(lines)),
        ]
      : richPlugins.current;
    // A new plugin list remakes every plugin view and Milkdown's root view re-wraps the editor's
    // element, blurring it. The New Tab field is plain in both modes (`plainInput`), so leaving shell
    // mode asks for the list it has: keep it, and the keyboard. A changed list returns focus to the
    // field that had it.
    const now = current.state.plugins;
    if (plugins.length === now.length && plugins.every((plugin, index) => plugin === now[index])) return;
    const focused = current.hasFocus();
    current.updateState(current.state.reconfigure({ plugins }));
    if (focused && !current.hasFocus()) current.focus();
  }, []);
  useLayoutEffect(configureLiteral, [configureLiteral, literal, plainInput]);
  // The markdown the field last emitted or applied; a different `value` comes from outside.
  const known = useRef(value);
  const latest = useRef({
    onChange,
    onCaret,
    onKeyDown,
    onCompositionChange,
    onBeforeInput,
    onSubmit,
    onReturnInput,
    onFirstInput,
    onReady,
    onUnplacedQuotes,
    onInlineViews,
    isInlineAttachment,
    inlineHidden,
    onCopy,
    onWholeSelection,
    onPasteFirst,
    onSlash,
    onEmoji,
    onMention,
    transformPaste,
  });
  const slashNamesNow = useRef(slashNames);
  const composing = useRef(false);
  /// The `/word` last told to `onSlash`.
  const slashTold = useRef<SlashTrigger | undefined>(undefined);
  /// Tells `onSlash` the `/word` at the caret, not while an input method composes (a candidate may
  /// replace it; `compositionend` tells it).
  /// The emoji token last told to `onEmoji`.
  const emojiTold = useRef<EmojiTrigger | undefined>(undefined);
  /// Tells `onEmoji` the emoji token at the caret, on any line; not while composing.
  const tellEmoji = (state: EditorState) => {
    const tell = latest.current.onEmoji;
    if (!tell || composing.current) return;
    const next = emojiTriggerAt(state);
    const told = emojiTold.current;
    if (sameEmoji(next, told)) return;
    emojiTold.current = next;
    tell(next);
  };
  /// The `@word` last told to `onMention`.
  const mentionTold = useRef<MentionTrigger | undefined>(undefined);
  /// Tells `onMention` the `@word` at the caret, on any line; not while composing.
  const tellMention = (state: EditorState) => {
    const tell = latest.current.onMention;
    if (!tell || composing.current) return;
    const next = mentionTriggerAt(state);
    const told = mentionTold.current;
    if (sameMention(next, told)) return;
    mentionTold.current = next;
    tell(next);
  };
  const tellSlash = (state: EditorState) => {
    const tell = latest.current.onSlash;
    if (!tell || composing.current) return;
    const next = slashTriggerAt(state);
    const told = slashTold.current;
    if (sameTrigger(next, told)) return;
    slashTold.current = next;
    tell(next);
  };
  const touched = useRef(false);
  // Focus asked for before the editor exists is applied once it does.
  const pendingFocus = useRef(false);
  // The selection to restore when the field regains focus without a click, and until when the
  // browser's placement is overruled (see `keepCaret`). Tied to `selectionKey`, not the text: two
  // chats can hold the same draft.
  const refocus = useRef<{ doc: ProseNode; selection: Selection; until: number; owner?: string } | null>(null);
  const owner = useRef(selectionKey);
  // The `selectionKey` whose draft the document last took from outside.
  const drawnFor = useRef(selectionKey);
  const surfacePlugins = useRef(plugins);
  /// Shift-Return and Option-Return: caret at the start of a new line (new list item in a list,
  /// exits an empty list item, new paragraph in a quote), scrolled into view. Without `multiline`,
  /// does nothing.
  const newLine = useCallback((state: EditorState, dispatch?: EditorView["dispatch"], editorView?: EditorView) => {
    if (!lines.current) return true;
    return splitOrLiftLine(state, dispatch, editorView);
  }, []);
  const empty = useRef<HTMLSpanElement>(null);
  // The field's text as plain lines until the editor exists (markdownField.css `.acpmux-md-standin`),
  // so the field has the editor's height from the first frame and the composer does not grow
  // (https://github.com/manaflow-ai/cmux/issues/48498). Empty: exactly one editor line; a draft: its
  // unformatted text, so an opening chat waits for the editor (unsettledHeights.ts) only with a draft.
  const standIn = useRef<HTMLDivElement>(null);
  const [made, setMade] = useState(false);
  const everMade = useRef(false);
  useUnsettledHeight(!made && value !== "");
  const attrs = useRef(attributes);
  // The latest props, written as the render commits (before the layout effects and the ref attach
  // that read them): every reader is a handler, an effect, the editor's plugins or `mount`, never the
  // render, and a write during render keeps the field out of the React Compiler.
  useInsertionEffect(() => {
    literalNow.current = literal;
    plainInputNow.current = plainInput || literal;
    latest.current = {
      onChange,
      onCaret,
      onKeyDown,
      onCompositionChange,
      onBeforeInput,
      onSubmit,
      onReturnInput,
      onFirstInput,
      onReady,
      onUnplacedQuotes,
      onInlineViews,
      isInlineAttachment,
      inlineHidden,
      onCopy,
      onWholeSelection,
      onPasteFirst,
      onSlash,
      onEmoji,
      onMention,
      transformPaste,
    };
    slashNamesNow.current = slashNames;
    owner.current = selectionKey;
    attrs.current = attributes;
  });
  const applyAttributes = () => {
    const dom = view.current?.dom;
    if (!dom) return;
    // Each write is a mutation WebKit lays out again, even of the same value; this runs every render.
    const current = attrs.current;
    if (!current) return;
    for (const name in current) {
      if (!Object.hasOwn(current, name)) continue;
      const attribute = current[name];
      if (attribute === undefined) {
        if (dom.hasAttribute(name)) dom.removeAttribute(name);
      } else if (dom.getAttribute(name) !== attribute) dom.setAttribute(name, attribute);
    }
  };
  // Written only on change: each write is an attribute mutation, and this runs every edit. A draft of
  // blank lines (Shift+Enter in an empty prompt) is not empty: the placeholder stayed on the first
  // line while the caret went down (Leo 2026-11-22: "the caret gets shot down past the composer as it
  // goes"). More than one block hides it too.
  const showPlaceholder = (markdown: string, compositionOverride?: boolean) => {
    const doc = view.current?.state.doc;
    const hide =
      (compositionOverride ?? (composing.current || view.current?.composing === true)) ||
      markdown !== "" ||
      (doc !== undefined && (doc.childCount > 1 || (doc.firstChild?.content.size ?? 0) > 0));
    if (empty.current && empty.current.hidden !== hide) empty.current.hidden = hide;
  };

  /// A paste's text as the surface writes it (`:shortcode:`s as emoji).
  const pasted = (text: string) => latest.current.transformPaste?.(text) ?? text;
  /// Asks the surface about typed or pasted text first; true when it consumed it.
  const beforeInput = (editorView: EditorView, text: string, paste = false) =>
    latest.current.onBeforeInput?.(text, {
      empty: !hasDraftContent(editorView.state.doc),
      composing: composing.current || editorView.composing,
      paste,
    }) === true;

  // Each placed attachment's element (composer/inlineNode.ts), told to the composer once per task.
  const inlineViews = useRef(new Map<string, HTMLElement>());
  const inlineTold = useRef(false);
  const tellInlineViews = () => {
    if (inlineTold.current) return;
    inlineTold.current = true;
    queueMicrotask(() => {
      inlineTold.current = false;
      latest.current.onInlineViews?.(new Map(inlineViews.current));
    });
  };
  const inline = useRef({
    add: (id: string, dom: HTMLElement) => {
      inlineViews.current.set(id, dom);
      tellInlineViews();
    },
    remove: (id: string, dom: HTMLElement) => {
      if (inlineViews.current.get(id) !== dom) return;
      inlineViews.current.delete(id);
      tellInlineViews();
    },
    hidden: () => latest.current.inlineHidden === true,
  });
  const inlineKnown = (id: string) => latest.current.isInlineAttachment?.(id) ?? true;
  // Whether this field's editor was made with placed attachments (`placesInline` in `mount`).
  const inlineOn = useRef(false);
  /// A copy or cut the surface writes itself (`onCopy`): the field's own copy is skipped, and a cut's
  /// selection goes as one edit.
  const copied = (editorView: EditorView, event: ClipboardEvent, cut: boolean) => {
    const surface = latest.current.onCopy;
    const { state } = editorView;
    // The strip view's hidden nodes are not the person's text: selecting only them copies and cuts
    // nothing (composer/inlineNode.ts onlyInline).
    if (latest.current.inlineHidden && !state.selection.empty && onlyInline(state.selection.content())) {
      event.preventDefault();
      return true;
    }
    if (!surface || state.selection.empty) return false;
    const copy = {
      parts: inlineOn.current ? selectionParts(state) : [],
      text: copiedText(state.selection.content()),
      whole: wholeSelected(state),
    };
    if (!copy.parts.length && copy.text) copy.parts.push({ text: copy.text });
    let committed = false;
    const originalDoc = state.doc;
    const originalSelection = state.selection;
    const originalOwner = owner.current;
    const commitCut = () => {
      if (committed) return false;
      committed = true;
      // Selection-only moves keep this document. An edit or chat switch keeps the newer draft instead of
      // applying an old Cut after the clipboard finishes staging.
      if (
        !cut ||
        view.current !== editorView ||
        editorView.isDestroyed ||
        owner.current !== originalOwner ||
        editorView.state.doc !== originalDoc
      )
        return false;
      editorView.dispatch(
        editorView.state.tr
          .setSelection(originalSelection)
          .deleteSelection()
          .scrollIntoView()
          .setMeta("uiEvent", "cut"),
      );
      return true;
    };
    let html: string | undefined;
    const result = surface(copy, cut, commitCut, (value) => (html = value));
    if (result === false) return false;
    event.preventDefault();
    // The text at once, and the surface's HTML (its pictures) with it; the surface's own write (the
    // host's, later) replaces it whole.
    event.clipboardData?.setData("text/plain", copy.text);
    if (html) event.clipboardData?.setData("text/html", html);
    if (cut && result !== "pending") commitCut();
    return true;
  };

  /// Replaces the document with `markdown`. Parsing drops trailing spaces ("/review ") and a trailing blank line, so spaces go back where the caret goes, and after a non-paragraph block (a quote put in for the reply) an empty paragraph takes the caret.
  const setDocument = (markdown: string, undoable = true) => {
    holdFlag(applyingValue, true, () => replaceDocument(markdown, undoable));
  };
  const replaceDocument = (markdown: string, undoable: boolean) => {
    // A field with placed attachments reads the value's tokens as nodes in the same edit (composer/inlineNode.ts placeTokensIn): undo/redo bring back nodes; typed or pasted token text is never read so. The first document (`undoable` false) is not an undoable edit: undo would restore its tokens as text.
    editor.current?.action((ctx) => {
      const parsed = ctx.get(parserCtx)(markdown);
      const current = ctx.get(editorViewCtx);
      if (!parsed) return;
      // Only the differing span is replaced, so caret and selection outside it stay put. Replacing the whole document put the caret at the end, and a value written while the web view had given the keyboard away left WebKit's caret at the front on return (Leo: "did we fix the cursor going to the front/general composer fixes yet!?").
      // The first document, and another chat's draft (`selectionKey` moved) even with the same text, are new: the caret goes to their end.
      const sameChat = drawnFor.current === owner.current;
      drawnFor.current = owner.current;
      // Tokens become nodes before the compare, so placed attachments compare as nodes.
      const next = inlineOn.current ? placeTokensIn(EditorState.create({ doc: parsed }).tr, inlineKnown).doc : parsed;
      const tr =
        sameChat && undoable
          ? replaceChanged(current.state.tr, next)
          : current.state.tr.replace(0, current.state.doc.content.size, new Slice(next.content, 0, 0));
      // A value from outside is not the person removing a placed attachment (composer/inlineNode.ts INLINE_REMOVE).
      if (inlineOn.current) tr.setMeta(INLINE_REMOVE, true);
      if (tr.docChanged) current.dispatch(tr.setMeta("addToHistory", undoable));
    });
    const current = view.current;
    if (!current) return;
    const tail = /[ \t]+$/.exec(markdown)?.[0];
    if (tail && !trailingSpaces(current)) {
      current.dispatch(current.state.tr.insertText(tail, current.state.doc.content.size - 1));
      return;
    }
    const { doc, schema } = current.state;
    if (!/\n[ \t]*\n$/.test(markdown) || !doc.lastChild || doc.lastChild.type === schema.nodes.paragraph) return;
    const tr = current.state.tr.insert(doc.content.size, schema.nodes.paragraph.create());
    current.dispatch(tr.setSelection(TextSelection.create(tr.doc, tr.doc.content.size - 1)));
  };

  const mount = useCallback(
    (root: HTMLDivElement | null) => {
      if (!root) return;
      let disposed = false;
      // A remade field (literal mode changed) keeps its old editor until the new one comes; the old
      // lines stay in the root, so the stand-in shows only before the first editor.
      if (standIn.current && !everMade.current) {
        standIn.current.textContent = known.current;
        standIn.current.hidden = false;
      }
      showPlaceholder(known.current);
      // Placed attachments only in a field with a place to draw them (`onInlineViews`): the composer's,
      // in either attachment view, so the view switch never remakes the editor.
      const placesInline = latest.current.onInlineViews !== undefined;
      inlineOn.current = placesInline;
      // The value the editor's first document was made from; a later one (a send cleared the draft
      // mid-creation) is applied once made, empty too.
      let madeFrom: string | undefined;
      // A paste shows its end, caret right after it (Leo 2026-10-20, as in Claude Code desktop).
      // Milkdown's clipboard plugin dispatches without asking ProseMirror to scroll, so a long paste left
      // the field (scrolls past eight lines) at the top. Set while an unconsumed paste runs; its dispatch
      // is synchronous inside it.
      let pasting = false;
      // When the last composition ended (event timeStamp), for the Return that commits it.
      let compositionEndedAt = -Infinity;
      // When the open composition last showed it is live (event timeStamp): its start or update, an input method's key, composing input.
      let compositionActiveAt = -Infinity;
      // Set from a passed-on Return until its key comes up: a paragraph an input method may still insert for that key is the same Return.
      let returnTaken = false;
      // Whether a Return key is down: a paragraph input with no key behind it (Dictation, a voice tool) is a draft line, never a send.
      let returnKeyDown = false;
      let wholeNow = false;
      // A paste that ends the draft shows the field's whole end, bottom inset too: WebKit's caret reveal stops short, leaving the last line under the bottom fade (markdownField.css). Every paste path ends here.
      let pastedEndFrame = 0;
      let stopPastedEndVisibility: (() => void) | undefined;
      const cancelPastedEnd = () => {
        if (pastedEndFrame) {
          cancelAnimationFrame(pastedEndFrame);
          pastedEndFrame = 0;
        }
        stopPastedEndVisibility?.();
        stopPastedEndVisibility = undefined;
      };
      const schedulePastedEnd = () => {
        cancelPastedEnd();
        if (disposed) return;
        const doc = root.ownerDocument;
        const waitForVisible = () => {
          stopPastedEndVisibility?.();
          stopPastedEndVisibility = onPageVisibilityChange((hidden) => {
            if (hidden) return;
            stopPastedEndVisibility?.();
            stopPastedEndVisibility = undefined;
            const currentView = view.current;
            if (currentView && Selection.atEnd(currentView.state.doc).to !== currentView.state.selection.to) return;
            schedulePastedEnd();
          }, doc);
        };
        if (isPageHidden(doc)) {
          waitForVisible();
          return;
        }
        stopPastedEndVisibility = onPageVisibilityChange((hidden) => {
          if (!hidden) return;
          if (pastedEndFrame) {
            cancelAnimationFrame(pastedEndFrame);
            pastedEndFrame = 0;
          }
          waitForVisible();
        }, doc);
        pastedEndFrame = requestAnimationFrame(() => {
          pastedEndFrame = 0;
          stopPastedEndVisibility?.();
          stopPastedEndVisibility = undefined;
          if (disposed) return;
          if (isPageHidden(doc)) {
            waitForVisible();
            return;
          }
          const field = root.parentElement;
          if (field) field.scrollTop = field.scrollHeight;
        });
      };
      const showPastedEnd = (state: EditorState) => {
        if (Selection.atEnd(state.doc).to !== state.selection.to) return;
        schedulePastedEnd();
      };
      // A paste read as Markdown (`richPasteMarkdown`) goes in as the blocks typing it would make; an end paragraph joins the text around the caret. False if the editor is not made or the Markdown does not parse: the paste goes in as plain lines.
      const insertMarkdown = (editorView: EditorView, markdown: string) => {
        const made = editor.current;
        if (!made) return false;
        let parsed: ProseNode | undefined;
        try {
          parsed = made.action((ctx) => ctx.get(parserCtx)(markdown));
        } catch {
          return false;
        }
        if (!parsed?.content.size) return false;
        // Open only at an end that is a paragraph: a pasted list or heading stays one, never joined to typed words.
        const content = withLineBreaks(parsed.content, editorView);
        const paragraph = editorView.state.schema.nodes.paragraph;
        const open = (node: ProseNode | null) => (node?.type === paragraph ? 1 : 0);
        const slice = new Slice(content, open(content.firstChild), open(content.lastChild));
        editorView.dispatch(editorView.state.tr.replaceSelection(slice).scrollIntoView());
        return true;
      };
      // A composition whose `compositionend` never reached the field (WebKit ends one on a node the
      // editor has replaced; macOS inline predictions) left the field composing: ProseMirror 1.42
      // dropped every key into its keymaps (Shift-Return, Backspace) and `beforeinput` refused each
      // line break, until the next composition (Lawrence, 2026-12-03: "shift enter in chat gui seems
      // to be broken"). A trusted key no input method took ends it here: ProseMirror's composition,
      // the field's flag, the composer's and the menus'. (prosemirror-view 1.43+ ends its own on any
      // key or input not marked composing, an input method's paragraph input too, and doubles a CJK
      // commit in the IME probes; the pin stays 1.42.4.) No
      // `compositionend` goes out, so input rules and Dictation's queue never see an end the browser
      // did not send, and neither after-composition guard takes the next key.
      const endComposition = (editorView: EditorView) => {
        if (editorView.composing) {
          // As ProseMirror's own composition timeout ends one: no restart, so a selected block is
          // never deleted.
          if (endProseComposition) endProseComposition(editorView);
          else (editorView as unknown as { input: { composing: boolean } }).input.composing = false;
        }
        spendCompositionGuard(editorView);
        compositionEndedAt = -Infinity;
        if (!composing.current) return;
        composing.current = false;
        latest.current.onCompositionChange?.(false);
        tellSlash(editorView.state);
        tellEmoji(editorView.state);
        tellMention(editorView.state);
      };
      // A key no input method took ends it. A script's key (`isTrusted` false, as a popup's dismiss
      // Escape) proves nothing and ends nothing.
      const endLostComposition = (editorView: EditorView, event: KeyboardEvent) => {
        if (isImeKeyEvent(event)) {
          compositionActiveAt = event.timeStamp;
          return;
        }
        if (event.isTrusted && (composing.current || editorView.composing)) endComposition(editorView);
      };
      const composerKeys = $prose(
        () =>
          new Plugin({
            props: {
              handleDOMEvents: {
                keydown: (_view, event) => {
                  endLostComposition(_view, event);
                  // A key ends the paste before it; what it types is its own step.
                  endPasteStep(_view, pasteStep.current);
                  joinsStep.current = false;
                  returnTaken = false;
                  returnKeyDown = isReturnKey(event);
                  // A caret the browser moved itself (an arrow key ProseMirror leaves to it) reaches editor state only at the next selectionchange. A key first saw the old selection: after ArrowRight collapsed a selected New Tab location, ProseMirror's keypress typed over the whole location. Its keydown flushes only DOM mutations, so read the selection here first.
                  if (!event.isComposing && event.keyCode !== 229 && !_view.composing) readDomSelection(_view);
                  latest.current.onKeyDown?.(event);
                  if (event.defaultPrevented) return true;
                  // Select-all must stay reliable in literal New Tab input: ProseMirror's keymap can be bypassed while the field switches from rich to plain mode, so handle it here too.
                  if (
                    plainInputNow.current &&
                    (event.metaKey || event.ctrlKey) &&
                    !event.altKey &&
                    !event.shiftKey &&
                    !event.isComposing &&
                    (event.key === "a" || event.key === "A") &&
                    (event.metaKey || !/Mac|iPhone|iPad|iPod/.test(globalThis.navigator?.platform ?? ""))
                  ) {
                    event.preventDefault();
                    selectAll(_view.state, _view.dispatch);
                    return true;
                  }
                  // A Return an input method or Dictation passed on (keyCode 229) never reaches ProseMirror's keymap, which reads it as Enter and splits the paragraph: in Leo's chat that was all a dictated prompt's Return did (2026-10-21). The Return that commits a composition stays the input method's; later ones are Return.
                  const returnInput = latest.current.onReturnInput;
                  const plainReturn = !event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey;
                  if (returnInput && isImeKeyEvent(event) && isReturnKey(event) && plainReturn) {
                    if (event.isComposing || composing.current) return true;
                    // WebKit's commit Return just after compositionend: ProseMirror's keydown swallows it and clears its after-composition guard (imeKeys.ts). Kept from it, the guard stayed armed and took the next key, so a quick Shift-Return sent.
                    if (event.timeStamp - compositionEndedAt <= COMMIT_RETURN_MS) return false;
                    event.preventDefault();
                    returnTaken = true;
                    returnInput();
                    return true;
                  }
                  // Shift-/Option-Return right after an input method committed: ProseMirror's WebKit guard drops any key within 500 ms of compositionend, so the browser broke the line itself and `beforeinput` sent the prompt. Run the keymaps here and spend the guard as ProseMirror does.
                  if (
                    isReturnKey(event) &&
                    (event.shiftKey || event.altKey) &&
                    !event.metaKey &&
                    !event.ctrlKey &&
                    !isImeKeyEvent(event) &&
                    !composing.current &&
                    !_view.composing &&
                    event.timeStamp - compositionEndedAt <= COMMIT_RETURN_MS
                  ) {
                    spendCompositionGuard(_view);
                    compositionEndedAt = -Infinity;
                    event.preventDefault();
                    _view.someProp("handleKeyDown", (handle) => handle(_view, event));
                    return true;
                  }
                  const submit = latest.current.onSubmit;
                  if (submit && event.key === "Enter" && !event.shiftKey && !event.altKey && !isImeKeyEvent(event)) {
                    event.preventDefault();
                    submit(known.current, { cmd: event.metaKey || event.ctrlKey });
                    return true;
                  }
                  return false;
                },
                // Shift-Return's line comes from the keymap, never from this input.
                beforeinput: (_view, event) => {
                  const returnInput = latest.current.onReturnInput;
                  const input = event as InputEvent;
                  if (input.isComposing) compositionActiveAt = event.timeStamp;
                  // Without a rich keymap, the browser can still do Cmd-B itself.
                  if (
                    plainInputNow.current &&
                    (input.inputType.startsWith("format") ||
                      input.inputType === "insertOrderedList" ||
                      input.inputType === "insertUnorderedList")
                  ) {
                    event.preventDefault();
                    return true;
                  }
                  if (!returnInput || (input.inputType !== "insertParagraph" && input.inputType !== "insertLineBreak"))
                    return false;
                  // A line break with no key behind it (Dictation's "new paragraph") long after the composition last showed life: that composition was lost, not this input's.
                  if (
                    !input.isComposing &&
                    composing.current &&
                    event.timeStamp - compositionActiveAt > LOST_COMPOSITION_MS
                  )
                    endComposition(_view);
                  // An input method can emit paragraph input without a keydown; candidate confirmation is still composition even if isComposing is omitted.
                  if (input.isComposing || composing.current) {
                    event.preventDefault();
                    return true;
                  }
                  event.preventDefault();
                  // A browser line break is a Shift-/Option-Return no keymap took: a new line, never a send.
                  if (input.inputType === "insertLineBreak") {
                    returnTaken = false;
                    newLine(_view.state, _view.dispatch, _view);
                    return true;
                  }
                  if (returnTaken) returnTaken = false;
                  else if (returnKeyDown || !lines.current) returnInput();
                  else {
                    // No Return key behind it: add the line Shift-Return would, so a dictated message with paragraphs stays one draft (Leo: "wait that message got
                    // split up and queued").
                    splitOrLiftLine(_view.state, _view.dispatch, _view);
                  }
                  return true;
                },
                keyup: () => {
                  returnTaken = false;
                  returnKeyDown = false;
                  return false;
                },
                compositionstart: (_view, event) => {
                  compositionActiveAt = event.timeStamp;
                  composing.current = true;
                  showPlaceholder(known.current);
                  latest.current.onCompositionChange?.(true);
                  return false;
                },
                compositionupdate: (_view, event) => {
                  compositionActiveAt = event.timeStamp;
                  return false;
                },
                compositionend: (_view, event) => {
                  compositionEndedAt = event.timeStamp;
                  composing.current = false;
                  showPlaceholder(known.current, false);
                  latest.current.onCompositionChange?.(false);
                  tellSlash(_view.state);
                  tellEmoji(_view.state);
                  tellMention(_view.state);
                  return false;
                },
                // A paste carrying images (files, a data: <img> in HTML as Chrome's Copy Image does, or `![…](data:…)` text) gives the field only plain text: the composer attaches the images as chips (its document paste listener). Otherwise each became a full-size image node sent as `![…](data:…)` text (Leo 2026-10-20).
                // Files copied in Finder also put names on the clipboard as text: not a prompt. With no text, ProseMirror moves focus to a stand-in for 50 ms, and keys typed then lost their spaces.
                // A text drop past what a prompt carries goes to the surface whole, before ProseMirror lays out every line (Leo, 2026-10-25: "the composer should never ever freeze"). Smaller drops are ProseMirror's.
                drop: (editorView, event) => {
                  const data = event.dataTransfer;
                  // A drag from inside the field moves its own text, as ProseMirror does.
                  if (editorView.dragging) return false;
                  if (!data) return false;
                  if (literalNow.current) {
                    if (data.files.length || dataTransferHasFiles(data)) return false;
                    const text = data.getData("text/plain");
                    if (!text) return false;
                    const at = editorView.posAtCoords({ left: event.clientX, top: event.clientY });
                    if (at)
                      editorView.dispatch(
                        editorView.state.tr.setSelection(TextSelection.near(editorView.state.doc.resolve(at.pos))),
                      );
                    insertPlain(editorView, text);
                    event.preventDefault();
                    return true;
                  }
                  const files = data.files.length > 0 || dataTransferHasFiles(data);
                  const whole = files ? "" : data.getData("text/plain");
                  if (files ? !inlineOn.current || !latest.current.onInlineViews : whole.length <= PASTE_FILE_CHARS)
                    return false;
                  // Intake places its pending atom at the selection synchronously; a drop belongs at the pointer, not over text selected earlier.
                  const at = editorView.posAtCoords({ left: event.clientX, top: event.clientY });
                  if (at) {
                    const tr = editorView.state.tr;
                    tr.setSelection(TextSelection.near(tr.doc.resolve(at.pos)));
                    editorView.dispatch(tr);
                  }
                  if (!files && !beforeInput(editorView, whole, true)) return false;
                  // File intake listens on the document: keep propagation, but stop ProseMirror inserting the file's text/HTML payload.
                  event.preventDefault();
                  return true;
                },
                // Copying a selection with attachments is the surface's: it puts text and attachments on the pasteboard together (Leo, 2026-11-01: "select all in
                // composer which also selects all the attachments as the copy as well").
                copy: (editorView, event) => copied(editorView, event, false),
                cut: (editorView, event) => copied(editorView, event, true),
                paste: (editorView, event) => {
                  // A copy made in a composer goes back in by the surface's plan; a link it ends in gets the space every pasted link gets.
                  const pasteFrom = editorView.state.selection.from;
                  joinsStep.current = false;
                  beginPasteStep(editorView, pasteStep.current, event, joinsStep);
                  // Paste and Match Style (⇧⌘V, ⌥⇧⌘V, the prompt's menu: plainPaste.ts) is the copy's words at
                  // the caret, nothing else: no Markdown blocks, no pictures or files lifted out of it, no chip
                  // under the file size. WebKit hands its event the HTML and files too; Chromium the text only.
                  const words = plainPasteWords(event);
                  // Shell mode takes every paste as the copy exactly (the literal branch below), a plain one too.
                  if (words !== undefined && !literalNow.current) {
                    const plain = withoutBreakPlaceholders(words);
                    event.preventDefault();
                    if (!beforeInput(editorView, plain, true)) insertPasted(editorView, plain);
                    showPastedEnd(editorView.state);
                    return true;
                  }
                  if (latest.current.onPasteFirst?.(event)) {
                    event.preventDefault();
                    spaceAfterPastedLink(editorView, pasteFrom);
                    return true;
                  }
                  const data = event.clipboardData;
                  if (!data) return false;
                  if (literalNow.current) {
                    const text = data.getData("text/plain") || htmlText(data.getData("text/html"));
                    if (text) insertPasted(editorView, text);
                    event.preventDefault();
                    showPastedEnd(editorView.state);
                    return true;
                  }
                  // Text past what a prompt carries goes to the surface whole, before anything parses it (ProseMirror would lay out every line): the composer attaches it as a file (pastedText.ts PASTE_FILE_CHARS).
                  // With files beside it WebKit withholds plain text: the HTML's is the paste's (pasteText.ts, issue 59851).
                  const whole = pastedPlainText(data);
                  if (whole.length > PASTE_FILE_CHARS && !data.files.length && beforeInput(editorView, whole, true)) {
                    event.preventDefault();
                    return true;
                  }
                  const lifted = liftInlineImages(whole);
                  if (!data.files.length && !htmlHasDataImage(data.getData("text/html")) && !lifted.attachments.length)
                    return false;
                  event.preventDefault();
                  // The picture itself is on the clipboard (file or data: <img>): the `![…](…)` beside it is only markup, never text.
                  const carriesImage = fileListHasImage(data.files) || htmlHasDataImage(data.getData("text/html"));
                  const plain = pasteIsOnlyFileNames(data)
                    ? ""
                    : carriesImage
                      ? withoutMarkdownImages(lifted.text)
                      : lifted.text;
                  if (!plain.trim() || beforeInput(editorView, plain, true)) return true;
                  insertPasted(editorView, pasted(plain));
                  showPastedEnd(editorView.state);
                  return true;
                },
              },
              handleTextInput: (editorView, _from, _to, text) => beforeInput(editorView, text),
              handlePaste: (editorView, event, slice) => {
                beginPasteStep(editorView, pasteStep.current, event, joinsStep);
                if (literalNow.current) {
                  const data = event.clipboardData;
                  const text = data?.getData("text/plain") || htmlText(data?.getData("text/html") ?? "");
                  if (text) insertPasted(editorView, text);
                  showPastedEnd(editorView.state);
                  return true;
                }
                // A copy of the prompt's own text with a placed attachment carries it (node, by id); other pastes are plain text.
                if (placesInline && sliceHoldsInline(slice)) {
                  editorView.dispatch(editorView.state.tr.replaceSelection(slice).scrollIntoView());
                  return true;
                }
                // A paste is its plain text as copied; HTML alone goes in as its text. Left to Milkdown, plain paste was parsed as markdown (`<br />` placeholders, HTML or JSX source went in as tags) and HTML as rich nodes (Leo 2026-10-21: "line breaks ... as <br />").
                // VS Code's paste is Milkdown's (a code block in its language).
                const data = event.clipboardData;
                // Paste and Match Style went in at the DOM paste handler above; this one is plain only with no words.
                const plainOnly = isPlainPaste(event);
                const markdown =
                  data &&
                  !plainOnly &&
                  !data.getData("vscode-editor-data") &&
                  !editorView.state.selection.$from.parent.type.spec.code
                    ? richPasteMarkdown(data)
                    : undefined;
                if (markdown !== undefined) {
                  // The surface sees the text as copied first (a huge paste is the composer's chip).
                  if (beforeInput(editorView, data?.getData("text/plain") || markdown, true)) return true;
                  const pastedFrom = editorView.state.selection.from;
                  if (insertMarkdown(editorView, pasted(markdown))) {
                    spaceAfterPastedLink(editorView, pastedFrom);
                    showPastedEnd(editorView.state);
                    return true;
                  }
                }
                if (data && !data.getData("vscode-editor-data")) {
                  const html = data.getData("text/html");
                  const text = data.getData("text/plain");
                  const plain = text ? withoutBreakPlaceholders(text) : html ? htmlText(html) : "";
                  if (plain) {
                    if (beforeInput(editorView, plain, true)) return true;
                    insertPasted(editorView, pasted(plain));
                    showPastedEnd(editorView.state);
                    return true;
                  }
                }
                const plain = data?.getData("text/plain");
                // The surface sees the text as copied (a huge paste becomes a chip), else the slice's text (HTML-only paste).
                if (
                  beforeInput(editorView, plain || slice.content.textBetween(0, slice.content.size, "\n", "\n"), true)
                )
                  return true;
                pasting = true;
                queueMicrotask(() => {
                  pasting = false;
                });
                return false;
              },
            },
            // Whichever plugin inserts the paste, the selection ends after it; scroll the field there.
            appendTransaction: (transactions, _previous, state) => {
              if (!pasting || !transactions.some((tr) => tr.docChanged)) return null;
              pasting = false;
              showPastedEnd(state);
              return transactions.some((tr) => tr.scrolledIntoView) ? null : state.tr.scrollIntoView();
            },
            // Report every document and caret change; the composer's menu follows the caret.
            view: () => ({
              update: (next, previous) => {
                tellSlash(next.state);
                tellEmoji(next.state);
                tellMention(next.state);
                const whole = wholeSelected(next.state);
                if (whole !== wholeNow) {
                  wholeNow = whole;
                  latest.current.onWholeSelection?.(whole);
                }
                if (next.state.doc.eq(previous.doc)) {
                  if (!next.state.selection.eq(previous.selection)) latest.current.onCaret?.(caretOf(next));
                  return;
                }
                // Before the editor exists, writing the document would read as an empty prompt and wipe the draft; the document made is `known` then.
                if (!editor.current) return;
                const markdown = promptMarkdown(editor.current, next, inlineOn.current);
                showPlaceholder(markdown);
                // A value applied from outside comes back unchanged: not a user edit.
                if (markdown === known.current) return;
                known.current = markdown;
                if (!echoes.current) echoes.current = createEchoRing();
                pushEcho(echoes.current, markdown);
                if (!touched.current) {
                  touched.current = true;
                  latest.current.onFirstInput?.();
                }
                latest.current.onChange(markdown, caretOf(next));
              },
            }),
          }),
      );
      // WebKit clears the selection when the web view gives the keyboard to the app (another pane, tab, workspace, the palette) and on return puts a contenteditable's caret at the start; ProseMirror took that as the person's caret and keys landed at the front. A focus no click placed now restores the saved selection, also over a placement the browser makes just after focus.
      const keepCaret = $prose(() => {
        const caretAtStart = ({ doc, selection }: EditorState) =>
          selection.empty && selection.from === Selection.atStart(doc).from;
        const kept = (state: EditorState) => {
          const saved = refocus.current;
          if (!saved || saved.owner !== owner.current || !state.doc.eq(saved.doc)) return null;
          // Same document: the saved selection (text, node or all) holds.
          const selection = Selection.fromJSON(state.doc, saved.selection.toJSON());
          return selection.eq(state.selection) ? null : selection;
        };
        const leave = (editorView: EditorView) => {
          const { doc, selection } = editorView.state;
          refocus.current = { doc, selection, until: 0, owner: owner.current };
        };
        const enter = (editorView: EditorView) => {
          if (!refocus.current) return;
          refocus.current.until = performance.now() + KEEP_CARET_MS;
          const selection = kept(editorView.state);
          if (selection) editorView.dispatch(editorView.state.tr.setSelection(selection));
        };
        // The web view releasing the keyboard may blur only the window, the editor keeping focus.
        const focused = (editorView: EditorView) => editorView.dom.contains(document.activeElement);
        return new Plugin({
          view: (editorView) => {
            const windowBlur = () => {
              if (focused(editorView)) leave(editorView);
            };
            const windowFocus = () => {
              if (focused(editorView)) enter(editorView);
            };
            // Keep the editor's own window: the editor can be torn down after the global `window` is gone (a test's DOM unregistered before Milkdown's async destroy).
            const win = editorView.dom.ownerDocument.defaultView;
            win?.addEventListener("blur", windowBlur);
            win?.addEventListener("focus", windowFocus);
            return {
              destroy: () => {
                win?.removeEventListener("blur", windowBlur);
                win?.removeEventListener("focus", windowFocus);
              },
            };
          },
          props: {
            handleDOMEvents: {
              mousedown: () => {
                refocus.current = null;
                return false;
              },
              keydown: () => {
                refocus.current = null;
                return false;
              },
              blur: (editorView) => {
                leave(editorView);
                return false;
              },
              focus: (editorView) => {
                enter(editorView);
                return false;
              },
            },
          },
          appendTransaction: (transactions, _previous, state) => {
            const saved = refocus.current;
            if (!saved) return null;
            const docChanged = transactions.some((tr) => tr.docChanged);
            if (performance.now() > saved.until) {
              // Past the window only WebKit's start-of-doc caret is overruled: it arrives as a selectionchange that a busy page (an inbound message drawing) delivers well past 100 ms (Leo 2026-10-21, after another agent's steer). The person's own move comes with a key or click, which drop the saved selection first.
              if (docChanged) {
                // The draft changed while the field was away (a draft synced in, a command written): the kept selection follows the edit, so refocus lands in the new text, not WebKit's front caret (Leo: "did we fix the cursor going to the front").
                if (!transactions[0]?.before.eq(saved.doc)) return null;
                let selection = saved.selection;
                for (const tr of transactions) selection = selection.map(tr.doc, tr.mapping);
                refocus.current = { ...saved, doc: state.doc, selection };
                return null;
              }
              if (!caretAtStart(state)) return null;
            } else if (docChanged) {
              refocus.current = null;
              return null;
            }
            const selection = kept(state);
            return selection ? state.tr.setSelection(selection) : null;
          },
        });
      });
      const blockKeys = $prose(() =>
        keymap({
          // Milkdown swaps the base Backspace's joinBackward for joinTextblockBackward, which cannot lift a quote at the document's start and joins one into prior text, and its list Backspace runs joinBackward instead of lifting an item out of its list. Undo an input rule first, then lift a quote or list item at the start of its first paragraph.
          Backspace: (state, dispatch) => {
            if (undoInputRule(state, dispatch)) return true;
            const { selection } = state;
            if (!(selection instanceof TextSelection) || !selection.empty) return false;
            const { $from } = selection;
            if (
              $from.depth < 2 ||
              $from.parentOffset !== 0 ||
              $from.parent.type !== state.schema.nodes.paragraph ||
              $from.index(-1) !== 0
            )
              return false;
            const parent = $from.node(-1).type;
            if (parent === state.schema.nodes.blockquote) return lift(state, dispatch);
            const item = state.schema.nodes.list_item;
            if (item && parent === item) return liftListItem(item)(state, dispatch);
            return false;
          },
          "Shift-Enter": newLine,
          // Option-Return is a new line too, as in Claude desktop; unbound, the browser's paragraph reached `beforeinput` as a Return and sent the prompt.
          "Alt-Enter": newLine,
        }),
      );
      void Editor.make()
        .config((ctx) => {
          ctx.set(rootCtx, root);
          madeFrom = known.current;
          ctx.set(defaultValueCtx, madeFrom);
          ctx.update(remarkStringifyOptionsCtx, (options) => ({
            ...options,
            bullet: "-" as const,
            emphasis: "*" as const,
          }));
          // The field fills a box and its caret shows focus: a text field is :focus-visible on every focus, so desktop.css's ring drew a rectangle inside it. The scroll margin covers the field's padding and the fade band, so a long draft scrolls the caret's whole line clear of the fade.
          ctx.update(editorViewOptionsCtx, (options) => ({
            ...options,
            attributes: { class: "acpmux-md", "data-focus-ring": "none" },
            // Tables use the same ProseMirror view as the markdown editor, with widths kept out of the
            // prompt document so resizing never changes the draft.
            nodeViews: {
              table: (node, view, getPos) => new ResizableTableView(node, view, getPos, undefined, 100),
            },
            // A copy's plain text is the lines as shown, not Milkdown's markdown (blank line as `<br />`); a view prop, so it runs before the clipboard plugin's.
            clipboardTextSerializer: copiedText,
            handleKeyDown: (view, event) => tableKeyDown(view, event, view.state.schema),
            handleDOMEvents: {
              copy: (view, event) => tableClipboard(view, event, (cell) => cell.textContent, false),
              cut: (view, event) => tableClipboard(view, event, (cell) => cell.textContent, false),
            },
            scrollMargin: FADE_BAND_PX,
          }));
        })
        .use(composerKeys)
        .use(surfacePlugins.current.map((plugin) => $prose(() => plugin)))
        .use(keepCaret)
        // A rewrap with no edit (the actions' width, a resize) keeps the caret in view too.
        .use($prose(() => caretInView(FADE_BAND_PX)))
        // A typed key's caret scroll lays the field out in the key's frame, not in its task.
        .use($prose(() => frameCaretScroll()))
        // The field's height moves to its text's on one motion; a value from outside lands at once.
        .use($prose(() => fieldGrowth(() => applyingValue.current)))
        .use(blockKeys)
        // Keep table selection behavior identical to the markdown editor. This must precede GFM's
        // table selection handling.
        .use(tableTextSelectPlugin)
        .use(boundedCommonmark)
        .use(gfm)
        .use(history)
        .use(clipboard)
        // Let a drag leave a table into ordinary document text, as in the markdown editor.
        .use(tableDragOutPlugin)
        .use(
          placesInline ? [inlineAttachmentNode, inlinePlugin(inline.current), $prose(() => inlineCaretPlugin())] : [],
        )
        .use($prose(() => slashTokensPlugin(() => slashNamesNow.current ?? NO_SLASH_NAMES)))
        // Finds each cmux deeplink, drawn as plain text (composer/deeplinkTokens.ts).
        .use($prose(() => deeplinkTokensPlugin()))
        // One it knows draws as what it names, its text still the link (composer/deeplinkTitles.ts).
        .use($prose(() => deeplinkTitlesPlugin(draftLinkTitles())))
        // `@` mentions as inline chips while the composer refresh is on (composer/mentionChips.ts).
        .use($prose(() => mentionChipsPlugin()))
        // Multi-digit ordered lists widen their marker gutter (markdownField.css `--acpmux-ol-indent`).
        .use($prose(() => orderedListDigitsPlugin()))
        .create()
        .then((made) => {
          if (disposed) {
            void made.destroy();
            return;
          }
          editor.current = made;
          view.current = made.ctx.get(editorViewCtx);
          // Its page hears Paste and Match Style's key before the field does (plainPaste.ts).
          installPlainPaste(view.current.dom.ownerDocument);
          richPlugins.current = view.current.state.plugins;
          configureLiteral();
          remark.current = made.ctx.get(remarkCtx);
          if (known.current || known.current !== madeFrom) setDocument(known.current, false);
          showPlaceholder(known.current);
          // In the task the editor's lines went in, so no frame draws both or neither. It keeps no copy of the draft: a hidden second copy is one more node for page find to match.
          if (standIn.current) {
            standIn.current.hidden = true;
            standIn.current.textContent = "";
          }
          everMade.current = true;
          setMade(true);
          applyAttributes();
          for (const quote of pendingQuotes.current.splice(0)) insertReplyQuote(made, view.current, quote);
          tellSlash(view.current.state);
          tellEmoji(view.current.state);
          tellMention(view.current.state);
          if (pendingFocus.current) focusRoute(view.current, "system", "the editor is ready: its pending focus");
          latest.current.onReady?.();
          window.dispatchEvent(new window.Event(COMPOSER_READY_EVENT));
        });
      return () => {
        disposed = true;
        cancelPastedEnd();
        // A quote taken while the editor was being made goes back to the owner, not with the field.
        const unplaced = pendingQuotes.current.splice(0);
        if (unplaced.length) latest.current.onUnplacedQuotes?.(unplaced);
        void editor.current?.destroy();
        editor.current = undefined;
        view.current = undefined;
        remark.current = undefined;
        richPlugins.current = [];
      };
    },
    [configureLiteral, newLine],
  );

  // A value from outside (a send cleared it, the menu wrote a command) replaces the document.
  useLayoutEffect(() => {
    if (value === known.current) {
      if (echoes.current) clearEchoes(echoes.current);
      return;
    }
    // An earlier edit's render arriving after a later one (a paste's text, then its chip in the same task): the value is that edit's echo, not an outside write; writing it back would remove the chip.
    if (echoes.current && consumeEcho(echoes.current, value)) {
      return;
    }
    if (echoes.current) clearEchoes(echoes.current);
    // Before the editor exists the value becomes its default content.
    known.current = value;
    if (editor.current) return setDocument(value);
    // Its stand-in and placeholder show it until then, at its height.
    if (standIn.current && !everMade.current) standIn.current.textContent = value;
    showPlaceholder(value);
  }, [value]);
  useLayoutEffect(applyAttributes);
  // A new command list recolours the prompt's command words (an editor made later reads it).
  useLayoutEffect(() => {
    const current = view.current;
    if (current) current.dispatch(setSlashNames(current.state.tr, slashNames ?? NO_SLASH_NAMES));
  }, [slashNames]);

  const wrapper = useRef<HTMLDivElement | null>(null);
  // A long draft scrolls inside this box past its cap (markdownField.css): the edge with more draft is marked and the CSS fades it (Leo 2026-10-21). DOMs with no layout (jsdom, happy-dom) have no observers and nothing scrolls.
  useEffect(
    () =>
      wrapper.current && typeof ResizeObserver === "function" && typeof MutationObserver === "function"
        ? // No mark while the field settles to its draft's height (composer/fieldGrowth.ts).
          followScrollEdges(wrapper.current, "y", { quietWhile: SETTLING_SCROLLER_ATTRIBUTE })
        : undefined,
    [],
  );
  // Thumb fades in while the draft scrolls, out at rest, like the transcript's (scrollers.ts
  // SHOWN_SCROLLER_ATTRIBUTE; Leo 2026-11-22: "the thumb only appears when it's relevant").
  useEffect(() => (wrapper.current ? followShownScrollerFade(wrapper.current) : undefined), []);
  // The thumb also shows for a moment when the draft's length changes while it overflows (Leo
  // 2026-11-23: "it should only appear briefly when the length changes, or when you scroll").
  useEffect(
    () => (wrapper.current && typeof ResizeObserver === "function" ? flashThumbOnLength(wrapper.current) : undefined),
    [],
  );
  // In the composer's box the scrollbar runs down its right edge, clear of the actions (composerScrollLane.ts).
  useEffect(
    () => (wrapper.current && typeof ResizeObserver === "function" ? followActionsWidth(wrapper.current) : undefined),
    [],
  );
  // In the composer's box, text ink stands on the controls' centre line (composerTextCenter.ts).
  useEffect(() => (wrapper.current ? followTextCenter(wrapper.current) : undefined), []);
  const handle = useRef<MarkdownFieldHandle>(undefined);
  useImperativeHandle(
    ref,
    () =>
      (handle.current = {
        focus: () => {
          if (view.current) view.current.focus();
          else pendingFocus.current = true;
        },
        setCaret: (offset) => {
          const current = view.current;
          if (!current) return;
          refocus.current = null;
          const { doc } = current.state;
          const first = doc.firstChild;
          // Inside the first paragraph if it is one; past a longer offset or another block, the end.
          const inside = first?.isTextblock && offset <= first.content.size;
          const at = inside ? 1 + Math.max(0, offset) : doc.content.size;
          current.dispatch(current.state.tr.setSelection(TextSelection.near(doc.resolve(at), inside ? 1 : -1)));
        },
        setSelection: (selectionStart, selectionEnd, selectionDirection) => {
          const current = view.current;
          if (!current) return;
          refocus.current = null;
          const { doc } = current.state;
          const startPos = plainPosition(doc, selectionStart);
          const endPos = plainPosition(doc, selectionEnd);
          const anchor = selectionDirection === "backward" ? endPos : startPos;
          const focus = selectionDirection === "backward" ? startPos : endPos;
          current.dispatch(current.state.tr.setSelection(TextSelection.create(doc, anchor, focus)));
        },
        value: () => known.current,
        caret: () => (view.current ? caretOf(view.current) : 0),
        type: (markdown) => {
          if (!editor.current) return false;
          refocus.current = null;
          // Not `known`: the view plugin reports the change as the user's.
          setDocument(markdown);
          const current = view.current;
          if (current) {
            const end = current.state.doc.content.size;
            current.dispatch(current.state.tr.setSelection(TextSelection.near(current.state.doc.resolve(end), -1)));
          }
          return true;
        },
        quoteReply: (markdown) => {
          const made = editor.current,
            current = view.current;
          refocus.current = null;
          if (!made || !current) {
            pendingQuotes.current.push(markdown);
            pendingFocus.current = true;
            return true;
          }
          insertReplyQuote(made, current, markdown);
          return true;
        },
        text: () => {
          const current = view.current;
          if (!current) return { value: known.current, selectionStart: 0, selectionEnd: 0 };
          const { doc, selection } = current.state;
          return {
            value: doc.textBetween(0, doc.content.size, "\n", "\n"),
            selectionStart: plainOffset(doc, selection.from),
            selectionEnd: plainOffset(doc, selection.to),
          };
        },
        atStart: () => {
          const current = view.current;
          if (!current) return false;
          const { doc, selection } = current.state;
          const { $from } = selection;
          return (
            selection.empty &&
            selection.from === Selection.atStart(doc).from &&
            $from.depth === 1 &&
            $from.parent.type.name === "paragraph"
          );
        },
        caretOnEdgeLine: (direction) => {
          const current = view.current;
          if (!current) return true;
          const { doc, selection } = current.state;
          // The selection's top (↑) or bottom (↓) end, as endOfTextblock measures it. A selected block (a rule) has no line to move within.
          const $end = direction === "up" ? selection.$from : selection.$to;
          if (!$end.parent.isTextblock) return true;
          // True when no text block lies before (↑) or after (↓) the end's (ignoring rules and block atoms) and the end is on its block's first (or last) visual line, as ProseMirror measures wrapped layout.
          const beyond =
            direction === "up"
              ? Selection.findFrom(doc.resolve($end.before()), -1, true)
              : Selection.findFrom(doc.resolve($end.after()), 1, true);
          if (beyond) return false;
          // A hardbreak or embedded newline before (↑) or after (↓) the caret means another line in
          // the same block, even in layout-less DOMs (jsdom) where endOfTextblock has no line rects.
          const hardbreak = doc.type.schema.nodes.hardbreak;
          const slice =
            direction === "up"
              ? $end.parent.content.cut(0, $end.parentOffset)
              : $end.parent.content.cut($end.parentOffset);
          let hasBreak = false;
          slice.descendants((node) => {
            if ((hardbreak && node.type === hardbreak) || (node.isText && node.text?.includes("\n"))) hasBreak = true;
            return !hasBreak;
          });
          if (hasBreak) return false;
          return current.endOfTextblock(direction);
        },
        writeText: (value, selectionStart, selectionEnd, selectionDirection) => {
          const current = view.current;
          if (!current) return;
          refocus.current = null;
          const { doc } = current.state;
          const old = doc.textBetween(0, doc.content.size, "\n", "\n");
          // Replace only the changed span, so surrounding formatting stays.
          let head = 0;
          while (head < old.length && head < value.length && old[head] === value[head]) head += 1;
          let tail = 0;
          while (
            tail < old.length - head &&
            tail < value.length - head &&
            old[old.length - 1 - tail] === value[value.length - 1 - tail]
          )
            tail += 1;
          const tr = current.state.tr;
          if (old !== value) {
            const from = plainPosition(doc, head);
            const to = Math.max(from, plainPosition(doc, old.length - tail));
            const inserted = value.slice(head, value.length - tail);
            if (inserted) tr.insertText(inserted, from, to);
            else tr.delete(from, to);
          }
          const startPos = plainPosition(tr.doc, selectionStart);
          const endPos = plainPosition(tr.doc, selectionEnd);
          const anchor = selectionDirection === "backward" ? endPos : startPos;
          const focus = selectionDirection === "backward" ? startPos : endPos;
          tr.setSelection(TextSelection.create(tr.doc, anchor, focus));
          current.dispatch(tr);
        },
        focused: () => view.current?.hasFocus() ?? false,
        history: () => {
          const state = view.current?.state;
          const depth = state ? undoDepth(state) : 0;
          const redos = state ? redoDepth(state) : 0;
          return { undo: depth > 0, redo: redos > 0, depth, redoDepth: redos };
        },
        closeHistory: () => {
          const current = view.current;
          if (current) current.dispatch(closeHistory(current.state.tr));
        },
        undo: () => {
          if (view.current) undo(view.current.state, view.current.dispatch);
        },
        redo: () => {
          if (view.current) redo(view.current.state, view.current.dispatch);
        },
        selectAll: () => {
          refocus.current = null;
          if (view.current) selectAll(view.current.state, view.current.dispatch);
        },
        insertText: (text) => {
          if (!view.current || !text) return;
          refocus.current = null;
          insertPlain(view.current, text);
        },
        insertInline: (ids, replace, at) => {
          const current = view.current;
          if (!current) return false;
          refocus.current = null;
          // Attachments placed outside a paste event (a pasted or dropped picture, once read) are their own undo step: one ⌘Z removes the last ones, not earlier ones or prior typing (https://github.com/manaflow-ai/cmux/issues/49644). "restore" makes no step.
          if (at === "restore" || pasteStep.current.event) return insertInline(current, ids, replace, at);
          if (joinsStep.current) joinsStep.current = false;
          else endUndoStep(current);
          const went = insertInline(current, ids, replace, at);
          endUndoStep(current);
          return went;
        },
        removeInline: (id, caret) => {
          if (!view.current) return;
          removeInline(view.current, id, caret);
          joinsStep.current = caret === true;
        },
        plainPaste: () => {
          markPlainPaste(view.current?.dom.ownerDocument);
        },
        insertCommand: (name, insert) => {
          const current = view.current;
          const tr = current && commandEdit(current.state, name, insert);
          if (!current || !tr) return false;
          refocus.current = null;
          current.dispatch(tr);
          // What is typed next is its own undo step too.
          current.dispatch(closeHistory(current.state.tr));
          return true;
        },
        textBeforeCaret: () => (view.current ? emojiTextBefore(view.current.state) : undefined),
        replaceBeforeCaret: (back, insert, space = false) => {
          const current = view.current;
          const tr = current && emojiEdit(current.state, back, insert, space);
          if (!current || !tr) return false;
          refocus.current = null;
          current.dispatch(tr);
          current.dispatch(closeHistory(current.state.tr));
          return true;
        },
        typeThenReplace: (typed, back, insert) => {
          const current = view.current;
          if (!current || !current.state.selection.empty) return false;
          refocus.current = null;
          current.dispatch(current.state.tr.insertText(typed).scrollIntoView());
          const tr = emojiEdit(current.state, back + typed.length, insert, false);
          if (tr) current.dispatch(tr);
          current.dispatch(closeHistory(current.state.tr));
          return true;
        },
        mentionWord: () => (view.current ? mentionAround(view.current.state)?.query : undefined),
        insertMention: (text) => {
          const current = view.current;
          const tr = current && mentionEdit(current.state, text);
          if (!current || !tr) return false;
          refocus.current = null;
          current.dispatch(tr);
          current.dispatch(closeHistory(current.state.tr));
          return true;
        },
        inlineIds: () => (view.current ? inlineIds(view.current.state.doc) : undefined),
        orderInline: (ids) => {
          if (view.current) orderInline(view.current, ids);
        },
        element: () => wrapper.current,
        plainText: () => {
          const doc = view.current?.state.doc;
          return doc ? doc.textBetween(0, doc.content.size, "\n", "\n") : known.current;
        },
        insertTyped: (text) => {
          const current = view.current;
          if (!current) return;
          const { from, to } = current.state.selection;
          if (beforeInput(current, text)) return;
          current.dispatch(current.state.tr.insertText(text, from, to));
        },
        pasteText: (text) => {
          const current = view.current;
          if (!current) return;
          if (beforeInput(current, text, true)) return;
          // A paste event carrying `text` as plain clipboard text, so it takes a person's path (Milkdown markdown paste: blank lines kept, no paragraph split). Plain data, not a DataTransfer: jsdom lacks it and ClipboardEvent.
          const event = new Event("paste");
          Object.defineProperty(event, "clipboardData", {
            value: {
              types: ["text/plain"],
              files: [],
              getData: (type: string) => (type === "text/plain" || type === "Text" ? text : ""),
            },
          });
          current.pasteText(text, event as ClipboardEvent);
        },
        reset: (markdown = "") => {
          known.current = markdown;
          showPlaceholder(markdown);
          if (editor.current) setDocument(markdown);
          else if (standIn.current) standIn.current.textContent = markdown;
        },
        // Before the editor exists nothing was typed: the value is what came in.
        agentText: (markdown) => {
          if (!markdown) return "";
          if (markdown === known.current && view.current) {
            const fast = plainDocAgentText(view.current.state.doc);
            if (fast !== undefined) return fast;
          }
          return remark.current ? typedText(remark.current, markdown) : markdown;
        },
        format: (format, href) => {
          if (editor.current && view.current) applyFormat(editor.current, view.current, format, href);
        },
        formats: () => (view.current ? activeFormats(view.current.state) : new Set()),
        tableCapabilities: (at) => (view.current ? selectTableCellForTarget(view.current, at) : null),
        runTableAction: (action) => {
          const current = view.current;
          if (!current) return false;
          refocus.current = null;
          const applied = runTableAction(current, action);
          if (applied) current.dispatch(closeHistory(current.state.tr));
          return applied;
        },
      }),
    [],
  );

  return (
    <div
      className={`acpmux-md-field ${className ?? ""}`}
      // A long draft's thin scrollbar (scrollers.ts): the transcript's shown scroller (lane always reserved, thumb only while scrolling or pointer near) plus the minimal scroller's inset track, no thumb while settling.
      {...{ [SHOWN_SCROLLER_ATTRIBUTE]: "", [MINIMAL_SCROLLER_ATTRIBUTE]: "" }}
      // How a scrolled-up draft's foot fades (draftFoot.experiment.ts, markdownField.css).
      data-draft-foot={footArm}
      style={{ "--acpmux-md-fade-band": `${FADE_BAND_PX}px` } as React.CSSProperties}
      ref={(element: MarkdownFieldElement | null) => {
        wrapper.current = element;
        // A getter: the handle is made after this element attaches.
        if (element)
          Object.defineProperty(element, "acpmuxMarkdownField", { get: () => handle.current, configurable: true });
      }}
    >
      <span
        ref={empty}
        className={placeholderKey ? "acpmux-md-placeholder has-key" : "acpmux-md-placeholder"}
        aria-hidden="true"
      >
        {placeholderKey ? <span className="acpmux-md-placeholder-text">{placeholder}</span> : placeholder}
        {placeholderKey && <KeyHint keys={placeholderKey} />}
      </span>
      <div ref={standIn} className="acpmux-md-standin" aria-hidden="true" />
      <div ref={mount} className="acpmux-md-root" />
    </div>
  );
});

export const MarkdownField = React.memo(MarkdownFieldImpl, sameMarkdownFieldProps);
