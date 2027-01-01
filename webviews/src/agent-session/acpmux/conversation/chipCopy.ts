// A cmux link drawn as its chip (chips/CmuxLinkChip.tsx: a workspace's or chat's title) is text the
// page shows, not the text that was written: every path that turns a selection into text turns a
// chip into its link, as the plain link read before the chips (review of #38166). One module, so
// each serializer composes with it instead of rejecting the others: a reply's copy
// (selectionCopy.ts), math's (mathCopy.ts), the page's own copy of code and tables (``chipText``),
// and the selection a quote or the message menu reads (selectionReplyModel.ts, messageMenu.ts).

/// A cmux link's chip, whose words are a title. A Markdown link's chip (`data-cmux-link-label`) shows
/// the author's own words and copies as them, as its plain anchor did.
export const LINK_CHIP = "a[data-cmux-link]:not([data-cmux-link-label])";
const SHADOW_SKIP_TAG_RE = /^(?:STYLE|SCRIPT|LINK)$/;
const TRAILING_NL_RE = /\n+$/;
const LEADING_NL_RE = /^\n/;

function elementOf(node: Node): Element | null {
  return node.nodeType === Node.ELEMENT_NODE ? (node as Element) : node.parentElement;
}

function compareDocPosition(a: Element, b: Element): number {
  return a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1;
}

function walkShadowHosts(root: Element, range: Range, out: Element[]): void {
  for (let child = root.firstElementChild; child; child = child.nextElementSibling) {
    if (child.shadowRoot && range.intersectsNode(child)) out.push(child);
    if (child.firstElementChild) walkShadowHosts(child, range, out);
  }
}

function childIndexOf(element: Element): number {
  let index = 0;
  for (let sibling = element.previousSibling; sibling; sibling = sibling.previousSibling) {
    index += 1;
  }
  return index;
}

/// Each chip in `root` (a clone of a selection) as its link's text.
export function chipsAsLinks(root: ParentNode) {
  const chips = root.querySelectorAll(LINK_CHIP);
  for (let i = 0; i < chips.length; i += 1) {
    const chip = chips[i]!;
    chip.replaceWith(chip.getAttribute("href") ?? "");
  }
}

/// `range` reaching to the whole of a chip either end is inside (a selection of part of a chip's
/// title: its clone leaves out the anchor, so its link would be lost). The same range when neither
/// end is in a chip, so every other selection reads as it did.
export function withWholeChips(range: Range): Range {
  const startChip = elementOf(range.startContainer)?.closest(LINK_CHIP);
  const endChip = elementOf(range.endContainer)?.closest(LINK_CHIP);
  if (!startChip && !endChip) return range;
  const whole = range.cloneRange();
  if (startChip) whole.setStartBefore(startChip);
  if (endChip) whole.setEndAfter(endChip);
  return whole;
}

let last: { key: string; startContainer: Node; endContainer: Node; text: string | null } | undefined;

/**
 * The page's own text of `selected` with each chip as its link; null when it holds no chip (the
 * caller's text is the page's). The text around the chips is what a selection of it reads
 * (`Selection.toString`, from the live layout: a prompt's kept line ends and spaces, a code block's
 * indentation, a table's cells), and a highlighted code block, drawn in a shadow root a light
 * selection does not read, is read by a selection inside it. The person's selection is put back;
 * the answer for the same range and text is kept, so a `selectionchange` listener that reads it
 * again never sets the selection again.
 */
export function chipText(selected: Range): string | null {
  const range = withWholeChips(selected);
  const scope = elementOf(range.commonAncestorContainer);
  const owner = scope?.ownerDocument ?? document;
  const around = scope?.closest(LINK_CHIP);
  const chips: Element[] = [];
  if (around) {
    chips.push(around);
  } else if (scope) {
    const found = scope.querySelectorAll(LINK_CHIP);
    for (let i = 0; i < found.length; i += 1) {
      const chip = found[i]!;
      if (range.intersectsNode(chip)) chips.push(chip);
    }
  }
  if (!chips.length) return null;
  const key = `${range.startOffset}:${range.endOffset}:${range.toString()}`;
  if (
    last &&
    last.key === key &&
    last.startContainer === range.startContainer &&
    last.endContainer === range.endContainer
  )
    return last.text;
  // Where the text is not the page's selection text: each chip, and each shadow root's host.
  const breaks = chips;
  if (scope) walkShadowHosts(scope, range, breaks);
  if (breaks.length > 1) breaks.sort(compareDocPosition);
  const selection = owner.getSelection();
  // The person's selection as they made it: its anchor and focus, so a backward one stays backward
  // (a Reply placed at its focus, Shift-arrow growing the same end).
  const kept =
    selection && selection.rangeCount > 0 && selection.anchorNode && selection.focusNode
      ? ([selection.anchorNode, selection.anchorOffset, selection.focusNode, selection.focusOffset] as const)
      : null;
  const read = (start: Node, startOffset: number, end: Node, endOffset: number) => {
    if (!selection) return "";
    selection.setBaseAndExtent(start, startOffset, end, endOffset);
    // Not isCollapsed: WebKit calls a selection inside a shadow root collapsed (seen from the
    // document) while its toString reads its lines. A collapsed one reads "".
    return selection.toString();
  };
  let text = "";
  try {
    let fromNode: Node = range.startContainer;
    let fromOffset = range.startOffset;
    for (let i = 0; i < breaks.length; i += 1) {
      const element = breaks[i]!;
      const parent = element.parentNode!;
      const index = childIndexOf(element);
      text += read(fromNode, fromOffset, parent, index);
      if (element.matches(LINK_CHIP)) text += element.getAttribute("href") ?? "";
      else {
        // A block of code: its lines on their own, as the page's copy puts them.
        // From its first drawn element to its last: WebKit reads nothing of a selection set on the
        // shadow root itself.
        let first: Element | undefined;
        let end: Element | undefined;
        const shadowChildren = element.shadowRoot!.children;
        for (let j = 0; j < shadowChildren.length; j += 1) {
          const child = shadowChildren[j]!;
          if (SHADOW_SKIP_TAG_RE.test(child.tagName)) continue;
          if (!first) first = child;
          end = child;
        }
        const code = first && end ? read(first, 0, end, end.childNodes.length).replace(TRAILING_NL_RE, "") : "";
        if (code) {
          if (text && !text.endsWith("\n")) text += "\n";
          text += `${code}\n`;
        }
      }
      fromNode = parent;
      fromOffset = index + 1;
    }
    const tail = read(fromNode, fromOffset, range.endContainer, range.endOffset);
    text += text.endsWith("\n") ? tail.replace(LEADING_NL_RE, "") : tail;
  } finally {
    if (selection) {
      if (kept) selection.setBaseAndExtent(...kept);
      else selection.removeAllRanges();
    }
  }
  last = { key, startContainer: range.startContainer, endContainer: range.endContainer, text };
  return text;
}

/// The text of a person's selection with each chip as its link: the page's own when it holds none.
export function selectionText(selection: Selection): string {
  if (selection.rangeCount === 0) return selection.toString();
  return chipText(selection.getRangeAt(0)) ?? selection.toString();
}
