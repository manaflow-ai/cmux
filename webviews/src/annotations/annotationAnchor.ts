import { isPageHidden } from "../ui/visibleInterval";
// Where an annotation's text is, on any surface: character offsets over a root element's text nodes,
// skipping the surface's chrome (`skip`), so the same offsets find the same words after the root
// draws again or the page reloads. A surface names its root (a reply row, a markdown document, a
// diff file) and what it skips; the rest is shared.

const elementOf = (node: Node | null): Element | null =>
  node ? (node.nodeType === 1 ? (node as Element) : node.parentElement) : null;

export { elementOf as annotationElementOf };

function createAnnotationTextWalker(root: Element, skip: string): TreeWalker {
  const doc = root.ownerDocument;
  return doc.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
    acceptNode: (node) => {
      const parent = node.parentElement;
      const skipped = parent && parent !== root && skip ? parent.closest(skip) : null;
      if (!parent || (skipped && root.contains(skipped))) return NodeFilter.FILTER_REJECT;
      return NodeFilter.FILTER_ACCEPT;
    },
  });
}

/** `root`'s text nodes in order, without those inside an element `skip` matches (inside `root`). */
export function annotationTextNodes(root: Element, skip: string): Text[] {
  const out: Text[] = [];
  const walker = createAnnotationTextWalker(root, skip);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) out.push(node as Text);
  return out;
}

/** The character offset of a boundary point in `root`'s text. */
export function annotationOffset(root: Element, skip: string, container: Node, offset: number): number {
  const doc = root.ownerDocument;
  const point = doc.createRange();
  point.setStart(container, offset);
  point.collapse(true);
  let total = 0;
  const walker = createAnnotationTextWalker(root, skip);
  for (let raw = walker.nextNode(); raw; raw = walker.nextNode()) {
    const node = raw as Text;
    if (node === container) return total + Math.min(offset, node.length);
    // A text node that starts before the point (and does not hold it) lies wholly before it.
    if (point.comparePoint(node, 0) >= 0) break;
    total += node.length;
  }
  return total;
}

/** The range of `root`'s text from `start` to `end`, or undefined when its text is shorter. */
export function annotationRange(root: Element, skip: string, start: number, end: number): Range | undefined {
  const doc = root.ownerDocument;
  const range = doc.createRange();
  let total = 0;
  let started = false;
  const walker = createAnnotationTextWalker(root, skip);
  for (let raw = walker.nextNode(); raw; raw = walker.nextNode()) {
    const node = raw as Text;
    const next = total + node.length;
    if (!started && start < next) {
      range.setStart(node, start - total);
      started = true;
    }
    if (started && end <= next) {
      range.setEnd(node, Math.max(0, end - total));
      return range;
    }
    total = next;
  }
  return undefined;
}

/** `root`'s text, as the offsets count it. */
export function annotationText(root: Element, skip: string): string {
  let out = "";
  const walker = createAnnotationTextWalker(root, skip);
  for (let raw = walker.nextNode(); raw; raw = walker.nextNode()) out += (raw as Text).data;
  return out;
}

/** The boxes of a range's characters that have a size. */
export function visibleRects(range: Range): DOMRect[] {
  const container = range.commonAncestorContainer;
  const doc = container
    ? container.nodeType === 9
      ? (container as Document)
      : container.ownerDocument
    : typeof document === "undefined"
      ? undefined
      : document;
  if (isPageHidden(doc)) return [];
  const list = range.getClientRects?.();
  const rects: DOMRect[] = [];
  if (list) {
    for (let i = 0; i < list.length; i += 1) {
      const rect = list[i]!;
      if (rect.width > 0 && rect.height > 0) rects.push(rect);
    }
  }
  if (rects.length) return rects;
  const box = range.getBoundingClientRect?.();
  return box && box.width > 0 && box.height > 0 ? [box] : [];
}

export function unionOf(rects: readonly DOMRect[]): DOMRect {
  let left = Infinity;
  let top = Infinity;
  let right = -Infinity;
  let bottom = -Infinity;
  for (let i = 0; i < rects.length; i += 1) {
    const rect = rects[i]!;
    if (rect.left < left) left = rect.left;
    if (rect.top < top) top = rect.top;
    if (rect.right > right) right = rect.right;
    if (rect.bottom > bottom) bottom = rect.bottom;
  }
  return new DOMRect(left, top, right - left, bottom - top);
}
