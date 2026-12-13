/// The transcript's shell: the one `VirtualTranscript` every chat, pane and gallery draws. It keeps
/// the props' identity (stable callbacks, same-row lists), folds the top insets, reads bare `#N`
/// scopes once, declares a working turn's growth, and hands one renderer the result. Each renderer
/// is its own module: list/TanStackTranscript.tsx (the default), list/AnchoredList.tsx (its flag),
/// and TranscriptView.tsx (neither flag). Feature checks: list/listFlag.ts.
import React, { useRef } from "react";
import type { AcpmuxRow } from "./model";
import {
  newReferenceScopeCache,
  referenceScopes,
  type ReferenceScope,
  type ReferenceScopeCache,
  setReferenceChat,
} from "./conversation/bareReferences";
import { useStreamAppendDeclaration } from "./devMotionAudit";
import { AnchoredList } from "./list/AnchoredList";
import { anchoredListEnabled, tanStackVirtualEnabled } from "./list/listFlag";
import { TanStackTranscript } from "./list/TanStackTranscript";
import { type TranscriptReferences, LIST_PROPS, sameList } from "./transcript/references";
import { TranscriptView } from "./TranscriptView";
export { RowContent } from "./transcript/RowFrame";
export type { ScrollAnchor } from "./transcript/scrollAnchors";
export { JumpToLatest, JumpUp } from "./transcript/JumpButtons";

export type VirtualTranscriptProps = Omit<React.ComponentProps<typeof TranscriptView>, "references">;

/// The bare `#N` scopes of `source` (referenceScopes), kept as the last value while every scope is
/// unchanged: same reading of every earlier row, same scope for the last row's turn.
function useTranscriptReferences(
  source: readonly AcpmuxRow[],
  chat: string | undefined,
  folder: string | undefined,
): TranscriptReferences {
  const cache = useRef<ReferenceScopeCache>(undefined as unknown as ReferenceScopeCache);
  cache.current ??= newReferenceScopeCache();
  // The chat whose evidence its rows are read into, and its folder's remote (githubRefsStore.ts).
  setReferenceChat(cache.current, chat, folder);
  const held = useRef<
    | {
        source: readonly AcpmuxRow[];
        value: TranscriptReferences;
        lastTurn?: string;
        lastScope?: ReferenceScope;
      }
    | undefined
  >(undefined);
  const before = held.current;
  if (before?.source === source) return before.value;
  const kept = cache.current;
  const { generation, prefixLength, evidence } = kept;
  const scopeOf = referenceScopes(source, kept);
  const lastId = source.at(-1)?.id;
  const lastTurn = lastId === undefined ? undefined : kept.rowTurn.get(lastId);
  const lastScope = lastTurn === undefined ? undefined : scopeOf(lastTurn);
  const same =
    before !== undefined &&
    generation === kept.generation &&
    prefixLength === kept.prefixLength &&
    evidence === kept.evidence &&
    before.lastTurn === lastTurn &&
    before.lastScope === lastScope;
  const value = same ? before.value : { cache: kept, scopeOf };
  held.current = { source, value, lastTurn, lastScope };
  return value;
}

/// The transcript, redrawn only when what it is handed changes. The pane renders on every snapshot,
/// including a running command's output update, and used to pass new callbacks and new same-row
/// lists, re-rendering everything (bench/delta-renders.bench.ts: 1.07 renders per output update at
/// 75, 750 and 7,500 rows). Now callbacks are stable functions calling the pane's newest one
/// (presence still counts), same-row lists keep identity, and `sourceRows` (read only for bare `#N`)
/// reach the transcript as scopes. Streamed reply text reaches its row via streamingRow.ts.
export function VirtualTranscript(props: VirtualTranscriptProps) {
  // Newest props for the stable callbacks below, written during render so callbacks run in the
  // transcript's layout effects use this render's function.
  const latest = useRef(props);
  latest.current = props;
  const calls = useRef(new Map<string, (...args: unknown[]) => unknown>());
  const lists = useRef(new Map<string, readonly unknown[]>());
  const stable: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(props)) {
    if (typeof value === "function") {
      let call = calls.current.get(key);
      if (!call) {
        call = (...args: unknown[]) =>
          (latest.current as unknown as Record<string, ((...args: unknown[]) => unknown) | undefined>)[key]?.(...args);
        calls.current.set(key, call);
      }
      stable[key] = call;
    } else if (Array.isArray(value) && LIST_PROPS.has(key)) {
      const before = lists.current.get(key);
      const kept = before && sameList(before, value) ? before : value;
      lists.current.set(key, kept);
      stable[key] = kept;
    } else stable[key] = value;
  }
  const extraTopInset = stable.extraTopInset as number | undefined;
  if (extraTopInset) {
    stable.topInset = ((stable.topInset as number | undefined) ?? 0) + extraTopInset;
  }
  delete stable.extraTopInset;
  const source = (stable.sourceRows ?? stable.rows) as readonly AcpmuxRow[];
  delete stable.sourceRows;
  const references = useTranscriptReferences(
    source,
    stable.sessionId as string | undefined,
    stable.githubRepository as string | undefined,
  );
  // A working turn grows the transcript at its end: declare that layout move here so every
  // transcript (chat, pane, galleries), not only App.tsx, gets it.
  useStreamAppendDeclaration(props.working === true);
  // Native TanStack Virtual chat scroller (list/TanStackTranscript.tsx) is the default.
  if (tanStackVirtualEnabled())
    return <TanStackTranscriptMemo {...(stable as VirtualTranscriptProps)} references={references} />;
  if (anchoredListEnabled())
    return <AnchoredListMemo {...(stable as VirtualTranscriptProps)} references={references} />;
  return <TranscriptViewMemo {...(stable as VirtualTranscriptProps)} references={references} />;
}

const TranscriptViewMemo = React.memo(TranscriptView);
const AnchoredListMemo = React.memo(AnchoredList);
const TanStackTranscriptMemo = React.memo(TanStackTranscript);
