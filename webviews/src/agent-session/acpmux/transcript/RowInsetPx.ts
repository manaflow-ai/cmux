// The rows' side insets resolved once, as px, for every row to read (`cmux.acpmux.rowInsetPx` = "1", off by default).
// A row's `left` (conversation.css `.acpmux-row`) is calc(var(--cv-inset) + var(--cv-lead) - var(--cv-lead-outset)),
// three copies of the column's max()/clamp() over 100% once the variables are substituted: a percentage, so it stays
// a calc to the used value, and each row's computed style holds one of about 24 nodes (blink::CalculationValue and
// its CalculationExpression*Node tree). A chat that grows restyles its rows on each batch, and the styles it drops
// keep theirs until a collection: in a 20k-row x2 grow the snapshot held 15.7k such values, about 370k nodes and a
// 19.6 MB CalculationValueHandleMap (goal chats-flat-at-any-length, renderer MB).
// With the flag on, the spacer carries `data-row-inset-px`, and CSS alone does the rest (conversation.css
// `.acpmux-spacer[data-row-inset-px]`): the spacer is the size container, the thread and the stand-ins' layer compute
// the insets from the column tokens' -cq twins (100cqi) into registered lengths, and each row inherits a plain px
// length. No probe or observer: a width change restyles the thread in the frame it lays out.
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
