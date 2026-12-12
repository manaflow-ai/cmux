// The Chief web page's transcript (ChiefWeb.tsx loads this chunk once the page knows who is signed
// in, beside the ticket and the socket): the read-only virtual transcript and its row registry, the
// heaviest part of the page. The header, the composer and the sign-in states draw without it, as
// the guest page's do (agent-session/guest/GuestTranscript.tsx).
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ComponentProps,
} from "react";
import { VirtualTranscript } from "../agent-session/acpmux/VirtualTranscript";
import { readOnlyRegistry } from "../agent-session/acpmux/rows/registry";
import { GuestActionsBoundary } from "../agent-session/acpmux/conversation/GuestActionsBoundary";
import { toggleTurnFold } from "../agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../agent-session/acpmux/model";
import type { ChiefTranscript } from "./transcript";
import type { ScrollAnchor } from "../agent-session/acpmux/VirtualTranscript";

export function ChiefTranscriptView({
  transcript,
  rows,
  working,
  sessionId,
  expanded,
  setExpanded,
}: {
  transcript: ChiefTranscript;
  rows: readonly AcpmuxRow[];
  working: boolean;
  sessionId: string;
  expanded: Set<string>;
  setExpanded: (update: (open: Set<string>) => Set<string>) => void;
}) {
  const storageKey = `cmux.chief.scroll-anchor:${sessionId}`;
  const [openAt] = useState<ScrollAnchor | undefined>(() => {
    try {
      const raw = globalThis.localStorage?.getItem(storageKey);
      if (!raw) return undefined;
      const value = JSON.parse(raw) as Partial<ScrollAnchor>;
      return typeof value.rowId === "string" && typeof value.offset === "number" && Number.isFinite(value.offset)
        ? { rowId: value.rowId, offset: value.offset }
        : undefined;
    } catch {
      return undefined;
    }
  });
  const onAnchor = useCallback(
    (anchor: ScrollAnchor | null) => {
      try {
        if (anchor) globalThis.localStorage?.setItem(storageKey, JSON.stringify(anchor));
        else globalThis.localStorage?.removeItem(storageKey);
      } catch {
        // Storage can be unavailable in private browsing. The transcript remains usable in memory.
      }
    },
    [storageKey],
  );
  const anchorNow = useRef<(() => ScrollAnchor | null | undefined) | undefined>(undefined);
  useEffect(() => {
    // Closing the tab can skip React unmount and the pending settled-scroll save.
    const savePlace = () => {
      const anchor = anchorNow.current?.();
      if (anchor !== undefined) onAnchor(anchor);
    };
    const saveWhenHidden = () => {
      if (document.visibilityState === "hidden") savePlace();
    };
    document.addEventListener("visibilitychange", saveWhenHidden);
    window.addEventListener("pagehide", savePlace);
    return () => {
      document.removeEventListener("visibilitychange", saveWhenHidden);
      window.removeEventListener("pagehide", savePlace);
    };
  }, [onAnchor]);
  return (
    <GuestActionsBoundary>
      <LiveTranscriptContext.Provider value={transcript}>
        <VirtualTranscript
          rows={rows}
          sessionId={sessionId}
          openAt={openAt}
          onAnchor={onAnchor}
          anchorNow={anchorNow}
          expanded={expanded}
          onToggleActivity={(id, covers) => setExpanded((open) => toggleTurnFold([], open, id, covers))}
          working={working}
          registry={chiefRegistry}
          readOnly
        />
      </LiveTranscriptContext.Provider>
    </GuestActionsBoundary>
  );
}

// The virtualizer holds stable row shells while each mounted reply subscribes to its tokens.
const LiveTranscriptContext = createContext<ChiefTranscript | undefined>(undefined);
const Assistant = readOnlyRegistry.assistant!;
function LiveAssistant(props: ComponentProps<typeof Assistant>) {
  const transcript = useContext(LiveTranscriptContext)!;
  const row = useSyncExternalStore(
    (listener) => transcript.subscribeRow(props.row.id, listener),
    () => transcript.row(props.row.id) ?? props.row,
  );
  return <Assistant {...props} row={row} />;
}
const chiefRegistry = { ...readOnlyRegistry, assistant: LiveAssistant };
