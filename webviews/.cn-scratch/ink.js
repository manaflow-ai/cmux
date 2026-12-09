// Browser-side: (cardSel, rowSel) -> { card, problems: [...] }
window.__inkCheck = (cardSel, scopeSel) => {
  const card = document.querySelector(cardSel);
  if (!card) return { error: "no card " + cardSel };
  const scope = scopeSel ? card.querySelector(scopeSel) ?? card : card;
  const cardRect = card.getBoundingClientRect();
  const TOL = 0.75;
  const visible = (el) => {
    for (let e = el; e && e !== document.documentElement; e = e.parentElement) {
      const s = getComputedStyle(e);
      if (s.display === "none" || s.visibility === "hidden" || Number(s.opacity) < 0.05) return false;
      if (e.getAttribute("aria-hidden") === "true" && e.closest("[data-fit-probe], .acpmux-fit-probe")) return false;
    }
    return true;
  };
  const clip = (el, r) => {
    let { left, top, right, bottom } = r;
    for (let e = el.parentElement; e && e !== document.body; e = e.parentElement) {
      const s = getComputedStyle(e);
      if (/(hidden|clip|auto|scroll)/.test(s.overflowX + s.overflowY)) {
        const c = e.getBoundingClientRect();
        if (/(hidden|clip|auto|scroll)/.test(s.overflowX)) { left = Math.max(left, c.left); right = Math.min(right, c.right); }
        if (/(hidden|clip|auto|scroll)/.test(s.overflowY)) { top = Math.max(top, c.top); bottom = Math.min(bottom, c.bottom); }
      }
      if (s.clipPath && s.clipPath !== "none") { /* ignore */ }
    }
    return right - left > TOL && bottom - top > TOL ? { left, top, right, bottom } : null;
  };
  const ownerOf = (el) => el.closest("button, [role=button], a, input, textarea, [contenteditable=true], .acpmux-crown__time, .acpmux-crown__state-slot, .acpmux-crown__icon-badge, .acpmux-crown__chev, .acpmux-crown__name, .acpmux-crown__sub-badge") ?? el;
  const label = (el) => (el.className?.baseVal ?? el.className ?? el.tagName).toString().split(/\s+/).filter(Boolean).slice(0, 2).join(".") || el.tagName;
  const inks = [];
  const walker = document.createTreeWalker(scope, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
  for (let n = walker.currentNode; n; n = walker.nextNode()) {
    if (n.nodeType === 3) {
      if (!n.textContent.trim()) continue;
      const el = n.parentElement;
      if (!visible(el)) continue;
      const range = document.createRange();
      range.selectNodeContents(n);
      for (const r of range.getClientRects()) {
        const c = clip(n, r);
        if (c) inks.push({ owner: ownerOf(el), what: JSON.stringify(n.textContent.trim().slice(0, 16)), r: c });
      }
    } else if (n instanceof SVGSVGElement || n.tagName === "IMG") {
      if (!visible(n)) continue;
      const c = clip(n, n.getBoundingClientRect());
      if (c) inks.push({ owner: ownerOf(n), what: "<" + n.tagName.toLowerCase() + ">", r: c });
    }
  }
  const problems = [];
  const hit = (a, b) => Math.min(a.right, b.right) - Math.max(a.left, b.left) > TOL && Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > TOL;
  for (const i of inks) {
    const r = i.r;
    if (r.left < cardRect.left - TOL || r.right > cardRect.right + TOL || r.top < cardRect.top - TOL || r.bottom > cardRect.bottom + TOL)
      problems.push(`outside card: ${label(i.owner)} ${i.what} [${Math.round(r.left)}..${Math.round(r.right)}] card [${Math.round(cardRect.left)}..${Math.round(cardRect.right)}]`);
  }
  for (let a = 0; a < inks.length; a++) for (let b = a + 1; b < inks.length; b++) {
    const A = inks[a], B = inks[b];
    if (A.owner === B.owner || A.owner.contains(B.owner) || B.owner.contains(A.owner)) continue;
    if (hit(A.r, B.r)) problems.push(`overlap: ${label(A.owner)} ${A.what} x ${label(B.owner)} ${B.what}`);
  }
  return { card: [cardRect.left, cardRect.right], inks: inks.length, problems: [...new Set(problems)] };
};
