// The column's side insets on the thread once, not on each row (`cmux.acpmux.rowInsetPx` = "1", off by default).
// A row's `left` (conversation.css `.acpmux-row`) is calc(var(--cv-inset) + var(--cv-lead) - var(--cv-lead-outset)):
// three copies of the column's max()/clamp() over 100% once the variables are substituted, a percentage, so it stays
// a calc to the used value and each row's computed style holds one (blink::CalculationValue and its tree). A chat
// that grows restyles its rows on each batch, and the dropped styles keep theirs until a collection: in a 20k-row x2
// grow the snapshot held 15.7k such values, about 370k nodes and a 19.6 MB CalculationValueHandleMap (goal
// chats-flat-at-any-length, renderer MB).
// With the flag the spacer carries `data-row-inset-px` and CSS does the rest (conversation.css
// `.acpmux-spacer[data-row-inset-px]`): the thread and the stand-ins' layer take the column's insets, and each row
// sits --cv-lead (px) in from the thread's edge. In a synthetic 20k-row pane a width change's frame went from a
// 59 ms median (138 max) to 24 (48), and a root variable's restyle from 785 ms to 60 (styling-audit-unify).
export const ROW_INSET_PX_FLAG = "cmux.acpmux.rowInsetPx";

let on: boolean | undefined;
export function rowInsetPxOn(): boolean {
  if (on === undefined)
    try {
      on = globalThis.localStorage?.getItem(ROW_INSET_PX_FLAG) === "1";
    } catch {
      on = false;
    }
  return on;
}
