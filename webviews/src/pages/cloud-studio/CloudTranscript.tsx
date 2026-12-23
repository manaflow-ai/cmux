// A Cloud chat drawn by the agent pane: its log as acpmux records (cloudRecords.ts), folded by the
// pane's own client and drawn by the pane's own transcript, so a Cloud chat has the local chat's
// Markdown, tool rows, diffs and turn folds. Read only, as the guest page's: the Cloud helper owns
// the chat, so nothing here offers to fork, edit or answer through this Mac's daemon.
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { GuestActionsBoundary } from "../../agent-session/acpmux/conversation/GuestActionsBoundary";
import { turnView } from "../../agent-session/acpmux/conversation/turns";
import type { AcpmuxSnapshot } from "../../agent-session/acpmux/model";
import { VirtualTranscript } from "../../agent-session/acpmux/VirtualTranscript";
import { feedClient, type GuestFeed } from "../../agent-session/guest/GuestTranscript";
import { CloudRecords, extendsLog } from "./cloudRecords";
import type { StudioRow } from "./state";

/** Older history that never comes (the link dropped) lets the transcript ask again. */
const OLDER_TIMEOUT_MS = 10_000;

type Feed = { client: GuestFeed; records: CloudRecords; fed: readonly StudioRow[] };

export type CloudTranscriptProps = {
  sessionId: string;
  agent: string;
  rows: readonly StudioRow[];
  working: boolean;
  more: boolean;
  /** Messages sent from here: each one takes the reader to the end, as in a local chat. */
  sends: number;
  onHistory(): void;
};

export function CloudTranscript({ sessionId, agent, rows, working, more, sends, onHistory }: CloudTranscriptProps) {
  const [snapshot, setSnapshot] = useState<AcpmuxSnapshot>();
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(() => new Set());
  const feed = useRef<Feed | undefined>(undefined);
  const older = useRef<(() => void) | undefined>(undefined);
  const first = rows[0]?.seq;

  useLayoutEffect(() => {
    const client = feedClient(sessionId, setSnapshot);
    feed.current = { client, records: new CloudRecords(), fed: [] };
    return () => {
      feed.current = undefined;
      client.dispose();
    };
  }, [sessionId]);

  useLayoutEffect(() => {
    const now = feed.current;
    if (!now) return;
    if (extendsLog(now.fed, rows)) {
      const added = rows.slice(now.fed.length);
      if (added.length) now.client.feed(now.records.take(added), "live");
    } else {
      now.records = new CloudRecords();
      now.client.feed(now.records.take(rows), "snapshot");
    }
    now.fed = rows;
  }, [sessionId, rows]);

  useEffect(() => {
    older.current?.();
  }, [first]);

  const loadOlder = useCallback(
    () =>
      new Promise<void>((resolve) => {
        const timer = setTimeout(() => older.current?.(), OLDER_TIMEOUT_MS);
        older.current = () => {
          clearTimeout(timer);
          older.current = undefined;
          resolve();
        };
        onHistory();
      }),
    [onHistory],
  );

  const toggle = useCallback((id: string, covers: readonly string[] = []) => {
    setExpanded((open) => {
      const keys = [id, ...covers];
      const next = new Set(open);
      for (const key of keys) next.delete(key);
      if (!keys.some((key) => open.has(key))) next.add(id);
      return next;
    });
  }, []);

  const shown = useMemo(
    () =>
      snapshot
        ? turnView(snapshot.rows, expanded, {
            working,
            agentFamily: agent,
            ...(snapshot.turnStartedAtMs !== undefined ? { turnStartedAtMs: snapshot.turnStartedAtMs } : {}),
          })
        : [],
    [snapshot, expanded, working, agent],
  );

  return (
    <GuestActionsBoundary>
      <VirtualTranscript
        rows={shown}
        sessionId={sessionId}
        expanded={expanded}
        onToggleActivity={toggle}
        working={working}
        readOnly
        sends={sends}
        jumpButton
        showMinimap={false}
        canLoadOlder={more}
        historyFrom={snapshot?.historyFrom}
        onLoadOlder={loadOlder}
      />
    </GuestActionsBoundary>
  );
}
