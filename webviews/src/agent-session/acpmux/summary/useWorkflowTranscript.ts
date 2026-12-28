import { useCallback, useEffect, useMemo, useReducer, useRef, useState, useLayoutEffect } from "react";
import { useAutoRetry } from "../autoRetry";
import { useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import type { Subagent } from "../subagents/subagent";
import type { WorkflowAgent } from "./workflow";
import {
  workflowPaneRequest,
  WorkflowTranscript,
  type SubagentTranscriptRequest,
  type TranscriptRead,
} from "./workflowTranscript";

/// Selection owns the reader lifetime; its run's progress and this agent's state request a refresh.
export function useWorkflowTranscript(
  id: string | undefined,
  sessionId: string | undefined,
  enabled: boolean,
  agent: WorkflowAgent | undefined,
  read: TranscriptRead,
  connection: string,
) {
  const t = useT();
  const [revision, redraw] = useReducer((n: number) => n + 1, 0);
  const readRef = useRef(read);
  useLayoutEffect(() => {
    readRef.current = read;
  }, [read]);
  const request = useMemo(() => workflowPaneRequest(id), [id]);
  const [active, setActive] = useState<WorkflowTranscript>();
  useEffect(() => {
    if (!enabled || !request || request.sessionId !== sessionId) {
      setActive(undefined);
      return;
    }
    const next = new WorkflowTranscript(request, (params) => readRef.current(params), redraw);
    setActive(next);
    return () => next.dispose();
  }, [request, sessionId, enabled]);
  const reader = active?.request === request ? active : undefined;
  useEffect(() => {
    void reader?.refresh();
  }, [
    reader,
    agent?.lastProgressAt,
    agent?.progressVersion,
    agent?.state,
    agent?.doing,
    agent?.tokens,
    agent?.lastMessage,
    connection,
  ]);
  // A failed read is asked again on its own while the transcript shows (autoRetry.ts): it reads as
  // loading, and only a failure that lasts the house deadline says so, in one quiet line.
  const { stillTrying } = useAutoRetry(reader?.failed, () => void reader?.refresh(), {
    busy: reader?.loading ?? false,
    shown: enabled,
  });
  const rows = useMemo((): AcpmuxRow[] | undefined => {
    if (!enabled || !request || request.sessionId !== sessionId || !id) return undefined;
    // No loading words while the first page is read (Leo, 2026-11-27: "unnecesssary message"); only
    // a failure that lasts, or a short history, says so.
    const notice = stillTrying
      ? t("workflow.stillLoadingTranscript")
      : reader?.truncated
        ? t("workflow.historyLimited")
        : undefined;
    // The agent's rows as a chat's, with no line naming the chat it came from (Leo, 2026-11-22).
    return [
      ...(reader?.rows ?? []),
      ...(notice
        ? [
            {
              id: `${id}:notice`,
              version: revision,
              at: 0,
              kind: "notice",
              text: notice,
            },
          ]
        : []),
    ];
  }, [reader, id, request, t, revision, enabled, sessionId, stillTrying]);
  return {
    rows,
    loading: reader?.loading ?? false,
    canLoadOlder: reader?.canLoadOlder ?? false,
    historyFrom: reader?.historyFrom,
    loadOlder: () => reader?.loadOlder() ?? Promise.resolve(),
  };
}

/// Whether a non-workflow subagent view should pull `_acpmux/subagent_transcript` (Antigravity
/// `invoke_subagent` children). Newer `agy acp` builds stream bare child `tool_call` rows onto the
/// parent connection (populating `subagentViews`), omitting parent messages, thoughts, and
/// assistant chatter; once `agentId` is known, the pulled transcript is always authoritative.
export function shouldPullSubagentTranscript(input: {
  paneId: string | undefined;
  isWorkflowRequest?: boolean;
  canPullTranscript: boolean;
  kind?: string;
  agentId?: string;
}): boolean {
  return Boolean(
    input.paneId && !input.isWorkflowRequest && input.canPullTranscript && input.kind !== "workflow" && input.agentId,
  );
}

/// Pulled transcript for a non-workflow subagent whose child steps are served on demand through
/// `_acpmux/subagent_transcript` (Antigravity `invoke_subagent` children). Refreshes whenever the
/// subagent reports progress, streams child tool updates, or settles; supports older-page paging
/// and automatic retry.
export function useSubagentTranscript(
  paneId: string | undefined,
  sessionId: string | undefined,
  agentId: string | undefined,
  agent: Pick<Subagent, "state" | "action" | "tokens" | "toolUses" | "lastMessage" | "progressVersion"> | undefined,
  read: TranscriptRead | undefined,
  connection: string,
  streamedSignal?: number,
) {
  const t = useT();
  const [revision, redraw] = useReducer((n: number) => n + 1, 0);
  const request = useMemo<SubagentTranscriptRequest | undefined>(
    () => (paneId && sessionId && agentId && read ? { sessionId, agentId } : undefined),
    [paneId, sessionId, agentId, read],
  );
  const [active, setActive] = useState<WorkflowTranscript>();
  useEffect(() => {
    if (!request || !paneId || !read) {
      setActive(undefined);
      return;
    }
    const next = new WorkflowTranscript(request, (params) => read(params), redraw, paneId);
    setActive(next);
    return () => next.dispose();
  }, [request, paneId, read]);
  const reader = active?.request === request ? active : undefined;
  useEffect(() => {
    void reader?.refresh();
  }, [
    reader,
    agent?.state,
    agent?.action,
    agent?.tokens,
    agent?.toolUses,
    agent?.lastMessage,
    agent?.progressVersion,
    connection,
    streamedSignal,
  ]);
  const { stillTrying } = useAutoRetry(reader?.failed, () => void reader?.refresh(), {
    busy: reader?.loading ?? false,
    shown: Boolean(request),
  });
  const rows = useMemo((): AcpmuxRow[] | undefined => {
    if (!request || !paneId) return undefined;
    const notice = stillTrying
      ? t("workflow.stillLoadingTranscript")
      : reader?.truncated
        ? t("workflow.historyLimited")
        : undefined;
    return [
      ...(reader?.rows ?? []),
      ...(notice
        ? [
            {
              id: `${paneId}:notice`,
              version: revision,
              at: 0,
              kind: "notice",
              text: notice,
            },
          ]
        : []),
    ];
  }, [reader, paneId, request, t, revision, stillTrying]);
  const loadOlder = useCallback(() => reader?.loadOlder() ?? Promise.resolve(), [reader]);
  return {
    rows,
    loading: reader?.loading ?? false,
    canLoadOlder: reader?.canLoadOlder ?? false,
    historyFrom: reader?.historyFrom,
    loadOlder,
  };
}
