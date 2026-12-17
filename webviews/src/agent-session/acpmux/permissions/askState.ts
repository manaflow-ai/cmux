// The state the tool permission asks share (Unified C2, permissions/AskCard.tsx): the well's open state
// and the files a request would change.
import { useCallback, useMemo, useState } from "react";
import { toolFiles, type TurnFile } from "../diff";
import type { AcpmuxFileDiff } from "../model";

/// The well's open state for one ask: a new ask opens collapsed.
export function useAskExpand(askId: string) {
  const [open, setOpen] = useState<string>();
  const expanded = open === askId;
  const toggle = useCallback(() => setOpen((was) => (was === askId ? undefined : askId)), [askId]);
  const expand = useCallback(() => setOpen(askId), [askId]);
  return { expanded, toggle, expand };
}

/** The files a request would change, each with its edits and line counts. */
export function useProposedFiles(permissionId: string, diffs?: AcpmuxFileDiff[]): TurnFile[] {
  return useMemo(
    () => (diffs ? toolFiles([{ id: permissionId, title: "", status: "proposed", diffs }]) : []),
    [permissionId, diffs],
  );
}
