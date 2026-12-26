import { useContext, useMemo, type ReactNode } from "react";
import type { AcpmuxRow } from "../model";
import { TranscriptRowsContext } from "../pane/rowsStore";
import { ReplyNumbers, replyNumbers } from "./replyNumbers";

export function ReplyAnnotations({ row, children }: { row: AcpmuxRow; children: ReactNode }) {
  const store = useContext(TranscriptRowsContext);
  const numbers = useMemo(
    () => (row.text?.includes(":cmux-annotation{") ? replyNumbers(store.snapshot(), row) : undefined),
    [row, store],
  );
  return <ReplyNumbers.Provider value={numbers}>{children}</ReplyNumbers.Provider>;
}
