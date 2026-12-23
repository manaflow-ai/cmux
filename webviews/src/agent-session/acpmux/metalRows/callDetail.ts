// What an opened call was asked and what came back, as rows of their own under its line (conversation/ToolDetail.tsx):
// a `field` for each argument in the Input card, then the `result`. The calls drawn from their model (projectTools.ts)
// and those read from their component (readRow.ts) are put together here.
import type { InputField } from "../conversation/toolInputFields";
import type { MetalButton, MetalRow } from "./schema";

export type CallDetail = {
  /** Each argument in the order it came, under one heading. */
  input?: { head: string; fields: readonly InputField[] };
  /** The heading over what came back, and that; a hook's refusal may have no text. */
  output?: { head: string; text?: string; look?: "markdown"; wrap?: boolean; copy?: MetalButton };
};

export const resultId = (line: string) => `${line}:out`;

/** The rows under the line `id`. */
export function detailRows(id: string, { input, output }: CallDetail): MetalRow[] {
  const fields = input?.fields ?? [];
  const rows = fields.map(
    ({ key, text, look }, at): MetalRow => ({
      id: `${id}:in:${key}`,
      v: 0,
      k: "field",
      ...(at === 0 ? { head: input!.head } : { joins: true as const }),
      label: key,
      text,
      look,
      ...(at + 1 < fields.length && { more: true as const }),
    }),
  );
  if (!output) return rows;
  const { head, text, look, wrap, copy } = output;
  const result: MetalRow = {
    id: resultId(id),
    v: 0,
    k: "result",
    head,
    ...(text && { text }),
    ...(look && { look }),
    ...(wrap !== undefined && { wrap }),
    ...(copy && { buttons: [copy] }),
  };
  return [...rows, result];
}
