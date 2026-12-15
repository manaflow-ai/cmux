// A Claude Code subagent's own transcript, for a pane whose chat log holds none of its rows (Leo,
// 2026-12-14: "still cant see subagent transcripts............."). acpmux keys a Claude subagent by
// its Agent tool call (`<chat>/toolu_…`); a background agent's updates reach the chat's log, but a
// trimmed log or an adopted chat (`cmux chats open claude-code:<id>`) has none, and its pane drew
// "No messages yet". The daemon finds the file Claude Code wrote for that call
// (`_acpmux/subagent_transcript {toolUseId}`, hub/subagent_transcript.rs) and replays it; the pane
// draws its pages with the workflow agents' reader (summary/workflowTranscript.ts).
import { useEffect, useMemo, useReducer, useRef, useState } from "react";
import type { AcpmuxRow } from "../model";
import { WorkflowTranscript, type TranscriptRead } from "../summary/workflowTranscript";
import type { Subagent } from "./subagent";

/// How often a running subagent's transcript is read again, when no progress of it reaches the
/// pane (an adopted chat's background agent): its file grows with no event to say so.
export const LIVE_READ_MS = 4000;

export type ClaudeTranscriptRequest = { sessionId: string; toolUseId: string; agentId?: string };

/// The transcript request of Claude subagent `id` (`<chat>/toolu_…`) in chat `sessionId`: its Agent
/// call, and the id that call answered with when known. None for any other id.
export function claudeTranscriptRequest(
  id: string | undefined,
  sessionId: string | undefined,
  agentId?: string,
): ClaudeTranscriptRequest | undefined {
  if (!id || !sessionId) return undefined;
  const call = id.slice(id.lastIndexOf("/") + 1);
  if (!/^toolu_[A-Za-z0-9_-]{1,120}$/.test(call)) return undefined;
  return { sessionId, toolUseId: call, ...(agentId && /^[A-Za-z0-9_-]{1,128}$/.test(agentId) ? { agentId } : {}) };
}

/// The rows of subagent `id`'s transcript file, once `wanted` (its pane draws none of its own) and
/// the daemon serves it; undefined until a read returns a row, so a missing file leaves the pane
/// as it was. Once wanted for an id it stays so, and a running subagent is read again on its
/// progress and every `LIVE_READ_MS`.
export function useClaudeSubagentTranscript(
  id: string | undefined,
  sessionId: string | undefined,
  wanted: boolean,
  agent: Subagent | undefined,
  read: TranscriptRead<ClaudeTranscriptRequest> | undefined,
  connection: string,
): AcpmuxRow[] | undefined {
  const [, redraw] = useReducer((n: number) => n + 1, 0);
  const readRef = useRef(read);
  readRef.current = read;
  const request = useMemo(
    () => claudeTranscriptRequest(id, sessionId, agent?.agentId),
    [id, sessionId, agent?.agentId],
  );
  const key = request && `${request.sessionId}\u001f${request.toolUseId}`;
  const [engaged, setEngaged] = useState<string>();
  if (wanted && key && read && engaged !== key) setEngaged(key);
  const on = key !== undefined && engaged === key;
  const [reader, setReader] = useState<WorkflowTranscript<ClaudeTranscriptRequest>>();
  useEffect(() => {
    if (!on || !request) {
      setReader(undefined);
      return;
    }
    const next = new WorkflowTranscript(
      request,
      (params) => readRef.current?.(params) ?? Promise.reject(new Error("Not connected")),
      redraw,
    );
    setReader(next);
    return () => next.dispose();
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- one reader per engaged subagent; `request` follows `key`
  }, [on, key]);
  const running = agent?.state === "running";
  useEffect(() => {
    void reader?.refresh();
  }, [reader, agent?.state, agent?.tokens, agent?.toolUses, agent?.action, agent?.progressVersion, connection]);
  useEffect(() => {
    if (!reader || !running) return;
    const timer = setInterval(() => void reader.refresh(), LIVE_READ_MS);
    return () => clearInterval(timer);
  }, [reader, running]);
  return reader && reader.rows.length > 0 ? reader.rows : undefined;
}
