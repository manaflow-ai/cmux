// What an opened call was asked and what came back, as rows of their own under its line (conversation/ToolDetail.tsx):
// a `field` for each argument in the Input card, then the `result`. The calls drawn from their model (projectTools.ts)
// and those read from their component (readRow.ts) are put together here.
import type { InputField } from "../conversation/toolInputFields";
import { TAIL_CHARS, TAIL_LINES } from "../conversation/toolOutputModel";
import type { Translate } from "../i18n";
import type { MetalButton, MetalRow } from "./schema";

export type CallDetail = {
  /** Each argument in the order it came, under one heading. */
  input?: { head: string; fields: readonly InputField[] };
  /** The heading over what came back, which stands alone without one, and that; a hook's refusal may have no text. */
  output?: { head?: string; copy?: MetalButton } & OutputText;
};

/** What a call printed or answered, and how it is drawn. */
export type OutputText = Pick<MetalRow, "text" | "fold" | "look" | "raw" | "wrap">;

/** A long output shows its end, with Show all output under it (conversation/toolOutput.tsx). */
export const outputFold = (t: Translate) => ({
  more: t("shell.showAll"),
  less: t("shell.showLess"),
  tail: [TAIL_LINES, TAIL_CHARS] as const,
});

/** An output drawn as its Markdown, and as its text once its Raw is pressed. */
export const renderedOutput = (t: Translate) => ({ look: "markdown" as const, raw: t("subsession.raw") });

export const resultId = (line: string) => `${line}:out`;

/** The rows under the line `id`. */
export function detailRows(id: string, { input, output }: CallDetail): MetalRow[] {
  const fields = input?.fields ?? [];
  const rows = fields.map(({ key, text, look }, at): MetalRow => ({
    id: `${id}:in:${key}`,
    v: 0,
    k: "field",
    ...(at === 0 ? { head: input!.head } : { joins: true as const }),
    label: key,
    text,
    look,
    ...(at + 1 < fields.length && { more: true as const }),
  }));
  if (!output) return rows;
  const { copy, ...shown } = output;
  return [...rows, { id: resultId(id), v: 0, k: "result", ...shown, ...(copy && { buttons: [copy] }) }];
}
