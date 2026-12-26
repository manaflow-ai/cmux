/// <reference types="bun" />
// Lightweight stand-in `acpmux` WebSocket daemon for `bun run slim-ui` (both `--dev` and headless
// fast-check modes). Speaks the real JSON-RPC protocol expected by `AcpmuxDirectClient` (`direct.ts`)
// so the real reducer, `Conversation`, `Composer`, `AnnotationLayer`, and composer hat run unchanged.
import type { SlimEventRecord, SlimSessionSummary } from "./ndjson";

type ClientSocket = {
  send(data: string): void;
  close(code?: number, reason?: string): void;
};

export type SlimDaemonOptions = {
  events: SlimEventRecord[];
  session: SlimSessionSummary;
  /** Optional custom handler for `session/prompt`; defaults to echoing a steer/turn reply. */
  onPrompt?: (params: Record<string, unknown>, api: SlimDaemonApi) => void;
};

export type SlimDaemonApi = {
  readonly port: number;
  readonly endpoint: string;
  readonly sessionId: string;
  /** Appends an event to the session log and broadcasts `_acpmux/event` to connected panes. */
  pushEvent(partial: Omit<SlimEventRecord, "seq" | "sessionId" | "at"> & { at?: number }): SlimEventRecord;
  /** Updates session summary fields (status, queue, steering, turn, etc.). */
  updateSession(patch: Partial<SlimSessionSummary>): void;
  /** Replaces the entire event log and session summary (used by `--dev` fixture switching/replay). */
  reset(events: SlimEventRecord[], session: SlimSessionSummary): void;
  /** Returns all JSON-RPC methods received so far. */
  getMethods(): string[];
  /** Returns all `session/prompt` params received so far. */
  getPrompts(): Record<string, unknown>[];
  /** Resolves when at least one pane has sent `_acpmux/attach`. */
  waitForAttach(timeoutMs?: number): Promise<void>;
  /** Stops the WebSocket server. */
  stop(): void;
};

function promptTextFromParams(params: Record<string, unknown>): string {
  const prompt = params.prompt;
  if (typeof prompt === "string") return prompt;
  if (Array.isArray(prompt)) {
    return prompt
      .map((part) =>
        typeof part === "object" && part !== null && "text" in part ? String((part as { text: unknown }).text) : "",
      )
      .join("");
  }
  return "";
}

export function startSlimReplayDaemon(options: SlimDaemonOptions): SlimDaemonApi {
  let events: SlimEventRecord[] = options.events.map((event, index) => ({
    ...event,
    sessionId: options.session.sessionId,
    seq: index + 1,
  }));
  let session: SlimSessionSummary = {
    ...options.session,
    lastSeq: events.length,
  };

  const sockets = new Set<ClientSocket>();
  const methods: string[] = [];
  const prompts: Record<string, unknown>[] = [];
  let attached = false;
  const attachWaiters: Array<() => void> = [];

  const broadcast = (payload: Record<string, unknown>) => {
    const encoded = JSON.stringify(payload);
    for (const ws of sockets) {
      try {
        ws.send(encoded);
      } catch {
        sockets.delete(ws);
      }
    }
  };

  const pushEvent: SlimDaemonApi["pushEvent"] = (partial) => {
    const record: SlimEventRecord = {
      sessionId: session.sessionId,
      seq: events.length + 1,
      at: partial.at ?? Date.now(),
      dir: partial.dir,
      kind: partial.kind,
      msg: partial.msg,
    };
    events.push(record);
    session = { ...session, lastSeq: record.seq, updatedAt: record.at };
    broadcast({ jsonrpc: "2.0", method: "_acpmux/event", params: record });
    return record;
  };

  const updateSession: SlimDaemonApi["updateSession"] = (patch) => {
    session = { ...session, ...patch, lastSeq: events.length };
  };

  const reset: SlimDaemonApi["reset"] = (nextEvents, nextSession) => {
    events = nextEvents.map((event, index) => ({
      ...event,
      sessionId: nextSession.sessionId,
      seq: index + 1,
    }));
    session = { ...nextSession, lastSeq: events.length };
  };

  const defaultPromptHandler = (params: Record<string, unknown>) => {
    const text = promptTextFromParams(params);
    const meta = (params._meta as { acpmux?: Record<string, unknown> } | undefined)?.acpmux;
    const promptId = typeof meta?.promptId === "string" ? meta.promptId : `slim-prompt-${Date.now()}`;
    const isSteer = meta?.steer === true || (session.status === "running" && session.steering);
    if (isSteer) {
      pushEvent({
        dir: "mux",
        kind: "user_message",
        msg: { text, promptId, turnId: session.turn?.turnId ?? "turn-live", steer: true },
      });
      pushEvent({
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: "agent-1",
            _meta: { acpmux: { segment: `seg-steer-${events.length + 1}` } },
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: `Steered: ${text}` },
            },
          },
        },
      });
      return;
    }
    const turnId = `turn-${events.length + 1}`;
    updateSession({
      status: "running",
      turn: { turnId, promptId, startedAt: Date.now(), prompt: text },
    });
    pushEvent({ dir: "mux", kind: "user_message", msg: { text, promptId, turnId } });
    pushEvent({ dir: "mux", kind: "turn_started", msg: { prompt: text, promptId, turnId } });
    pushEvent({
      dir: "in",
      kind: "agent_message_chunk",
      msg: {
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: `Handled "${text}" in slim-ui replay.` },
          },
        },
      },
    });
    pushEvent({ dir: "mux", kind: "turn_end", msg: { stopReason: "end_turn", turnId } });
    pushEvent({ dir: "mux", kind: "turn_result", msg: { status: "completed", stopReason: "end_turn", turnId } });
    updateSession({ status: "idle", turn: undefined });
  };

  let apiRef!: SlimDaemonApi;

  const answer = (method: string, params?: Record<string, unknown>): unknown => {
    switch (method) {
      case "initialize":
        return {
          protocolVersion: 1,
          _meta: { acpmux: { origin: "local", extensions: [], operations: [] } },
        };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        attached = true;
        for (const resolve of attachWaiters.splice(0)) resolve();
        return {
          session,
          lastSeq: events.length,
          events,
          hasMore: false,
        };
      case "_acpmux/events": {
        const afterSeq = typeof params?.afterSeq === "number" ? params.afterSeq : undefined;
        if (afterSeq !== undefined) {
          const newer = events.filter((event) => event.seq > afterSeq);
          return { events: newer, hasMore: false, lastSeq: events.length };
        }
        return { events: [], hasMore: false, lastSeq: events.length };
      }
      case "_acpmux/trust":
      case "acp.trust.get":
        return { cwd: session.cwd, level: "trusted" };
      case "session/prompt": {
        const promptParams = params ?? {};
        prompts.push(promptParams);
        if (options.onPrompt) options.onPrompt(promptParams, apiRef);
        else defaultPromptHandler(promptParams);
        return { stopReason: "end_turn" };
      }
      case "session/cancel": {
        if (session.status === "running") {
          pushEvent({ dir: "mux", kind: "turn_end", msg: { stopReason: "cancelled" } });
          pushEvent({ dir: "mux", kind: "turn_result", msg: { status: "cancelled", stopReason: "cancelled" } });
          updateSession({ status: "idle", turn: undefined });
        }
        return null;
      }
      default:
        return null;
    }
  };

  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request, srv) {
      return srv.upgrade(request, { data: undefined })
        ? undefined
        : new Response("slim-ui acpmux daemon", { status: 426 });
    },
    websocket: {
      open(ws) {
        sockets.add(ws);
      },
      close(ws) {
        sockets.delete(ws);
      },
      message(ws, raw) {
        let parsed: { id?: number | string; method?: string; params?: Record<string, unknown> };
        try {
          parsed = JSON.parse(String(raw)) as {
            id?: number | string;
            method?: string;
            params?: Record<string, unknown>;
          };
        } catch {
          return;
        }
        if (!parsed.method) return;
        methods.push(parsed.method);
        const result = answer(parsed.method, parsed.params);
        if (parsed.id !== undefined) {
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: parsed.id, result }));
        }
      },
    },
  });

  const port = server.port ?? 0;
  apiRef = {
    port,
    endpoint: `ws://127.0.0.1:${port}/`,
    get sessionId() {
      return session.sessionId;
    },
    pushEvent,
    updateSession,
    reset,
    getMethods: () => [...methods],
    getPrompts: () => [...prompts],
    waitForAttach(timeoutMs = 15_000) {
      if (attached) return Promise.resolve();
      return new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          const index = attachWaiters.indexOf(done);
          if (index >= 0) attachWaiters.splice(index, 1);
          reject(new Error(`slim-ui daemon: timed out waiting for _acpmux/attach after ${timeoutMs}ms`));
        }, timeoutMs);
        const done = () => {
          clearTimeout(timer);
          resolve();
        };
        attachWaiters.push(done);
      });
    },
    stop() {
      for (const ws of sockets) {
        try {
          ws.close();
        } catch {
          // ignore close errors on shutdown
        }
      }
      sockets.clear();
      void server.stop(true);
    },
  };

  return apiRef;
}
