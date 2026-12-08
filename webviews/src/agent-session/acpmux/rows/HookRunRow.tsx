import { memo } from "react";
import { HookRunNote } from "../conversation/HookRunNote";
import { type RowProps } from "./rowProps";

/// A hook's run (acpmux `hook_run`), drawn only at the Verbose level (conversation/hookRun.ts).
export const HookRunRow = memo(
  function HookRunRow({ row }: RowProps) {
    return row.hookRun ? <HookRunNote row={row} run={row.hookRun} /> : null;
  },
  (a, b) => a.row.id === b.row.id && a.row.version === b.row.version,
);
