// Whether a card wraps its long lines, as the transcript's own blocks decide it (conversation/blockWrap.ts):
// one choice for each kind of block, the reader's, so a press in the app flips every card of the kind.
import { useMemo } from "react";
import { fileBlockKind, outputWraps, setBlockWrap, useBlockWrap } from "../conversation/blockWrap";
import type { MetalRow } from "./schema";

/** The action id of the Wrap lines button every row with a `wrap` has. */
export const WRAP = "wrap";

export type Wraps = {
  file: (path: string) => boolean;
  /** `text` as it is drawn, without color codes. */
  output: (text: string | undefined) => boolean;
};

/** The choices now: another object when one of them changes, in this pane or another. */
export function useWraps(): Wraps {
  const [prose] = useBlockWrap("prose");
  const [code] = useBlockWrap("code");
  // Until the reader picks, an output follows its own shape: a table does not wrap.
  const [plain] = useBlockWrap("output", true);
  const [table] = useBlockWrap("output", false);
  return useMemo(
    () => ({
      file: (path) => (fileBlockKind(path) === "prose" ? prose : code),
      output: (text) => (outputWraps(text) ? plain : table),
    }),
    [prose, code, plain, table],
  );
}

/** Runs a card's Wrap lines button. */
export function flipWrap({ k, label = "", wrap }: MetalRow): void {
  if (wrap !== undefined) setBlockWrap(k === "diff" ? fileBlockKind(label) : "output", !wrap);
}
