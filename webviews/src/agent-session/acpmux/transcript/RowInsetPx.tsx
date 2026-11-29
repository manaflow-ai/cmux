// The rows' side insets resolved once, as px, for every row to read (`cmux.acpmux.rowInsetPx` = "1", off by default).
// A row's `left` (conversation.css `.acpmux-row`) is calc(var(--cv-inset) + var(--cv-lead) - var(--cv-lead-outset)),
// three copies of the column's max()/clamp() over 100% once the variables are substituted: a percentage, so it stays
// a calc to the used value, and each row's computed style holds one of about 24 nodes (blink::CalculationValue and
// its CalculationExpression*Node tree). A chat that grows restyles its rows on each batch, and the styles it drops
// keep theirs until a collection: in a 20k-row x2 grow the snapshot held 15.7k such values, about 370k nodes and a
// 19.6 MB CalculationValueHandleMap (goal chats-flat-at-any-length, renderer MB).
// With the flag on, three hidden probes in the spacer (the rows' containing block's width) take each inset as their
// width; a ResizeObserver reads the used widths and writes them on the spacer as px (--acpmux-row-left-px,
// --acpmux-row-right-px, --acpmux-inset-px). The row rule and the stand-ins read those first and fall back to the
// calc as before, so the boxes are the same to the layout unit and a row's style holds a plain length. A change of
// any inset is a change of a probe's width, so the observer sees each one, in the frame it lays out, before paint.
import React from "react";

const FLAG = "cmux.acpmux.rowInsetPx";
const VARS = ["--acpmux-row-left-px", "--acpmux-row-right-px", "--acpmux-inset-px"] as const;

let on: boolean | undefined;
export function rowInsetPxOn(): boolean {
  if (on === undefined)
    try {
      on = globalThis.localStorage?.getItem(FLAG) === "1";
    } catch {
      on = false;
    }
  return on;
}

/// Inside `.acpmux-spacer`: writes the px insets on it while mounted, and clears them when gone.
export function RowInsetProbes(): React.ReactElement | null {
  const box = React.useRef<HTMLDivElement | null>(null);
  const enabled = rowInsetPxOn();
  React.useLayoutEffect(() => {
    const node = box.current;
    const spacer = node?.parentElement;
    if (!enabled || !node || !spacer) return;
    const probes = Array.from(node.children) as HTMLElement[];
    const clear = () => {
      for (const name of VARS) spacer.style.removeProperty(name);
    };
    const read = () => {
      const widths = probes.map((probe) => getComputedStyle(probe).width);
      // A hidden page (no box) or an inset under 0 (a probe's width stops at 0): the calc, as before.
      if (widths.some((width) => !width.endsWith("px") || !(parseFloat(width) > 0))) return clear();
      widths.forEach((width, index) => {
        if (spacer.style.getPropertyValue(VARS[index]!) !== width) spacer.style.setProperty(VARS[index]!, width);
      });
    };
    const observer = new ResizeObserver(read);
    for (const probe of probes) observer.observe(probe);
    read();
    return () => {
      observer.disconnect();
      clear();
    };
  }, [enabled]);
  if (!enabled) return null;
  return (
    <div ref={box} className="acpmux-row-inset-probes" aria-hidden>
      <i className="acpmux-row-inset-probe--left" />
      <i className="acpmux-row-inset-probe--right" />
      <i className="acpmux-row-inset-probe--inset" />
    </div>
  );
}
