// Whether a card's drawn things overlap or leave it: every visible text run and every glyph (svg, img) inside the
// card, clipped by the boxes that clip it (a cut title only draws what its box shows), checked pairwise. Two inks
// of one control (a badge's number over its mark, a button's glyph and label) may meet; two controls never do,
// and none draws outside the card. Run in the page: `page.evaluate(inkProblems, [card, scope, owners])`, so it
// is one self-contained function.

export type InkReport = { error?: string; inks: number; problems: string[] };

/** `card`: the card's selector; `scope`: where in it to look (default the card); `owners`: the selectors whose
 *  inks belong together (a control's parts). */
export function inkProblems([card, scope, owners]: [string, string | null, string]): InkReport {
  const cardElement = document.querySelector(card);
  if (!cardElement) return { error: `no ${card}`, inks: 0, problems: [] };
  const root = scope ? (cardElement.querySelector(scope) ?? cardElement) : cardElement;
  const cardBox = cardElement.getBoundingClientRect();
  const TOLERANCE = 0.75;
  type Box = { left: number; top: number; right: number; bottom: number };
  const shown = (element: Element) => {
    for (let at: Element | null = element; at && at !== document.documentElement; at = at.parentElement) {
      const style = getComputedStyle(at);
      if (style.display === "none" || style.visibility === "hidden" || Number(style.opacity) < 0.05) return false;
    }
    return true;
  };
  // The part of `box` the boxes around `from` (its own box first) let draw.
  const clipped = (from: Element, box: Box): Box | null => {
    let { left, top, right, bottom } = box;
    for (let at: Element | null = from; at && at !== document.body; at = at.parentElement) {
      const style = getComputedStyle(at);
      const edge = at.getBoundingClientRect();
      if (/hidden|clip|auto|scroll/.test(style.overflowX)) {
        left = Math.max(left, edge.left);
        right = Math.min(right, edge.right);
      }
      if (/hidden|clip|auto|scroll/.test(style.overflowY)) {
        top = Math.max(top, edge.top);
        bottom = Math.min(bottom, edge.bottom);
      }
    }
    return right - left > TOLERANCE && bottom - top > TOLERANCE ? { left, top, right, bottom } : null;
  };
  const ownerOf = (element: Element) => element.closest(owners) ?? element;
  const name = (element: Element) => {
    const raw = element.getAttribute("class") ?? element.tagName;
    return raw.split(/\s+/).filter(Boolean).slice(0, 2).join(".") || element.tagName;
  };
  const inks: { owner: Element; what: string; box: Box }[] = [];
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
  for (let node: Node | null = walker.currentNode; node; node = walker.nextNode()) {
    if (node.nodeType === Node.TEXT_NODE) {
      const parent = node.parentElement;
      if (!parent || !node.textContent?.trim() || !shown(parent)) continue;
      const range = document.createRange();
      range.selectNodeContents(node);
      for (const rect of range.getClientRects()) {
        const box = clipped(parent, rect);
        if (box) inks.push({ owner: ownerOf(parent), what: JSON.stringify(node.textContent.trim().slice(0, 16)), box });
      }
    } else if (node instanceof SVGSVGElement || node instanceof HTMLImageElement) {
      if (!shown(node)) continue;
      const box = clipped(node, node.getBoundingClientRect());
      if (box) inks.push({ owner: ownerOf(node), what: `<${node.tagName.toLowerCase()}>`, box });
    }
  }
  const problems: string[] = [];
  for (const ink of inks) {
    const { box } = ink;
    if (
      box.left < cardBox.left - TOLERANCE ||
      box.right > cardBox.right + TOLERANCE ||
      box.top < cardBox.top - TOLERANCE ||
      box.bottom > cardBox.bottom + TOLERANCE
    )
      problems.push(
        `outside the card: ${name(ink.owner)} ${ink.what} [${Math.round(box.left)}, ${Math.round(box.right)}] in [${Math.round(cardBox.left)}, ${Math.round(cardBox.right)}]`,
      );
  }
  const meet = (a: Box, b: Box) =>
    Math.min(a.right, b.right) - Math.max(a.left, b.left) > TOLERANCE &&
    Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > TOLERANCE;
  for (let first = 0; first < inks.length; first++)
    for (let second = first + 1; second < inks.length; second++) {
      const a = inks[first]!;
      const b = inks[second]!;
      if (a.owner === b.owner || a.owner.contains(b.owner) || b.owner.contains(a.owner)) continue;
      if (meet(a.box, b.box)) problems.push(`overlap: ${name(a.owner)} ${a.what} over ${name(b.owner)} ${b.what}`);
    }
  return { inks: inks.length, problems: [...new Set(problems)] };
}
