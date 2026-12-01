// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// A grown chat for benches: the production pane (a vite build of the pane's dev entry, served from a temp dir) on a
// stand-in acpmux that serves one chat of one turn, then grows it live by any number of finished turns (a question and
// its answer: two transcript rows each), as a chat that ran for days in an open tab does, and streams a turn into it
// on demand. The same daemon shape as chat-100k-flat.bench.ts's (its records, paging through daemonPage.ts
// `newestPage`, backpressure on the page's socket), cut to one chat and kept in one array, so a 1M-row chat's
// history pages cost the daemon no copy per ask.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { ServerWebSocket } from "bun";
import { PAPERCUT_CHAT, papercutEvents } from "../test/support/papercutChat";
import { newestPage } from "./daemonPage";

export type Rec = {
  sessionId: string;
  seq: number;
  at: number;
  dir: string;
  kind: string;
  msg: Record<string, unknown>;
};

const webviews = path.resolve(import.meta.dir, "..");

/// Builds the pane once and serves it; `stop` removes the build.
export async function servePane(): Promise<{
  origin: string;
  stop: () => void;
}> {
  const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "grown-chat-pane-"));
  const { build } = await import("vite");
  await build({
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    build: { outDir: out, emptyOutDir: true },
    logLevel: "error",
  });
  const statics = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = new URL(request.url).pathname;
      const file = Bun.file(path.join(out, pathname === "/" ? "index.html" : pathname));
      if (!(await file.exists())) return new Response("not found", { status: 404 });
      return new Response(file);
    },
  });
  return {
    origin: `http://127.0.0.1:${statics.port}`,
    stop: () => {
      void statics.stop(true);
      fs.rmSync(out, { recursive: true, force: true });
    },
  };
}

const update = (sessionUpdate: string, fields: Record<string, unknown>) => ({
  method: "session/update",
  params: { sessionId: "agent-1", update: { sessionUpdate, ...fields } },
});

/// The stand-in daemon for one chat. `url(origin)` opens the pane on it.
export function grownChatDaemon() {
  const id = PAPERCUT_CHAT;
  const seed = papercutEvents({ turns: 1, running: false });
  const records = seed.events as Rec[];
  const session: Record<string, unknown> = {
    ...seed.session,
    sessionId: id,
    title: "Grown chat",
    status: "ready",
  };
  let socket: ServerWebSocket<undefined> | undefined;
  let dropped = 0;
  const lastSeq = () => records.at(-1)?.seq ?? 0;
  const summary = () => ({ ...session, lastSeq: lastSeq() });
  // Asks by method, and the daemon's own ms answering them (a history page of a 1M-row chat is the daemon's cost,
  // not the pane's: the bench prints it so a slow jump is not read as the pane's).
  const asked = new Map<string, { n: number; ms: number }>();
  const answer = (ws: ServerWebSocket<undefined>, method: string, params: Record<string, unknown>): unknown => {
    switch (method) {
      case "initialize":
        return {
          protocolVersion: 1,
          _meta: {
            acpmux: { origin: "local", extensions: [], operations: [] },
          },
        };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach": {
        socket = ws;
        const { page, hasMore } = newestPage(records, {
          limit: Number(params.limit ?? 400),
          maxBytes: params.maxBytes,
        });
        return {
          session: summary(),
          lastSeq: lastSeq(),
          events: page,
          hasMore,
        };
      }
      case "_acpmux/events": {
        if (params.promptIndex === true) {
          const before = params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq);
          const prompts = records.filter((record) => record.kind === "user_message" && record.seq < before);
          return { events: prompts, hasMore: false, lastSeq: lastSeq() };
        }
        if (params.beforeSeq !== undefined) {
          const { page, hasMore } = newestPage(records, {
            limit: Number(params.limit ?? 400),
            beforeSeq: Number(params.beforeSeq),
            maxBytes: params.maxBytes,
          });
          return { events: page, hasMore, lastSeq: lastSeq() };
        }
        return { events: [], hasMore: false, lastSeq: lastSeq() };
      }
      default:
        return null;
    }
  };
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request, server) {
      return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const message = JSON.parse(String(raw)) as {
          id?: number;
          method: string;
          params?: Record<string, unknown>;
        };
        if (message.id === undefined) return;
        const began = performance.now();
        const result = answer(ws, message.method, message.params ?? {});
        const seen = asked.get(message.method) ?? { n: 0, ms: 0 };
        asked.set(message.method, {
          n: seen.n + 1,
          ms: seen.ms + performance.now() - began,
        });
        ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
      },
    },
  });
  const notify = (method: string, params: unknown) => {
    if (socket?.send(JSON.stringify({ jsonrpc: "2.0", method, params })) === 0) dropped += 1;
  };
  const emit = (dir: string, kind: string, msg: Record<string, unknown>) => {
    const record: Rec = {
      sessionId: id,
      seq: lastSeq() + 1,
      at: Date.now(),
      dir,
      kind,
      msg,
    };
    records.push(record);
    notify("_acpmux/event", record);
  };
  const setStatus = (status: string) => {
    session.status = status;
    notify("_acpmux/session_changed", {
      sessionId: id,
      session: summary(),
      kind: "status",
      seq: lastSeq(),
    });
  };
  const backpressured = () => (socket?.getBufferedAmount() ?? 0) > 1 << 20;
  let streams = 0;
  return {
    id,
    records,
    asked,
    dropped: () => dropped,
    url: (origin: string) =>
      `${origin}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${server.port}/`)}&token=t&scheme=cmux&session=${id}`,
    /// The newest answer's text start once `grow(turns)` is done.
    lastAnswer: (turns: number) => `Grown answer ${turns}:`,
    /// Grows the chat by `turns` finished turns, `batch` records a frame, waiting while the page's socket holds over
    /// 1 MB unread (as the daemon's writes would wait on it).
    async grow(turns: number, batch = 400) {
      for (let turn = 1, sent = 0; turn <= turns; turn++) {
        emit("mux", "user_message", { text: `Grown question ${turn}` });
        emit("mux", "turn_started", {});
        emit(
          "in",
          "agent_message_chunk",
          update("agent_message_chunk", {
            content: {
              type: "text",
              text: `Grown answer ${turn}: the checks on the merged head are green.`,
            },
          }),
        );
        emit("mux", "turn_result", { status: "completed" });
        sent += 4;
        if (sent >= batch) {
          sent = 0;
          // fixed-wait: one frame between batches, so the page applies them as it would a fast stream.
          await Bun.sleep(16);
          while (backpressured()) await Bun.sleep(16);
        }
      }
    },
    /// Starts a turn that streams `tps` reply chunks a second until the returned stop ends it. `marker` is the text
    /// its reply row starts with.
    stream(tps: number) {
      streams += 1;
      const marker = `Stream answer ${streams}:`;
      emit("mux", "user_message", { text: `Stream question ${streams}` });
      emit("mux", "turn_started", {});
      setStatus("running");
      let chunks = 0;
      const timer = setInterval(() => {
        chunks += 1;
        emit(
          "in",
          "agent_message_chunk",
          update("agent_message_chunk", {
            messageId: `stream-${streams}`,
            content: {
              type: "text",
              text: chunks === 1 ? `${marker} ` : `word ${chunks} of the reply. `,
            },
          }),
        );
      }, 1000 / tps);
      return {
        marker,
        chunks: () => chunks,
        stop() {
          clearInterval(timer);
          emit("mux", "turn_result", { status: "completed" });
          setStatus("ready");
        },
      };
    },
    stop: () => void server.stop(true),
  };
}
