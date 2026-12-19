// l10n-allow-file: benchmark stand-in daemon, not shipped UI.
// The production agent pane (vite build of its dev entry, as chat-100k-flat builds it) on a stand-in acpmux that
// serves one chat of fixture records and pages them as acpmux does (daemonPage.ts `newestPage`, hub/paging.rs), and
// streams a reply into a new newest turn on request: the transcript baseline's page, for any engine.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { ServerWebSocket } from "bun";
import { newestPage } from "../daemonPage";
import { type Rec, SESSION } from "./fixtureRecords";

const webviews = path.resolve(import.meta.dir, "../..");

/// Builds the production pane once into a temp dir (with source maps, for profiles); returns the dir.
export async function buildPane(minify = true): Promise<string> {
  const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "metal-baseline-pane-"));
  const { build } = await import("vite");
  await build({
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    build: { outDir: out, emptyOutDir: true, sourcemap: true, ...(minify ? {} : { minify: false }) },
    logLevel: "error",
  });
  return out;
}

export type StreamMode = { chunkBytes: number; everyMs: number; seconds: number };

/// The statics and the stand-in daemon for one chat. `stream` opens a new turn and appends `text` to its reply
/// `chunkBytes` at a time every `everyMs` for `seconds`, then ends the turn; it resolves with what it sent.
export function serveChat(dist: string, chat: { events: Rec[]; session: Record<string, unknown> }) {
  const events = chat.events.slice();
  const session = { ...chat.session } as Record<string, unknown>;
  const lastSeq = () => events.at(-1)?.seq ?? 0;
  const summary = () => ({ ...session, lastSeq: lastSeq() });
  const sockets = new Set<ServerWebSocket<undefined>>();
  const asked = new Map<string, number>();
  const answer = (method: string, params: Record<string, unknown>): unknown => {
    asked.set(method, (asked.get(method) ?? 0) + 1);
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach": {
        const { page, hasMore } = newestPage(events, {
          limit: Number(params.limit ?? 400),
          maxBytes: params.maxBytes,
        });
        return { session: summary(), lastSeq: lastSeq(), events: page, hasMore };
      }
      case "_acpmux/events": {
        if (params.promptIndex === true) {
          const before = params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq);
          return {
            events: events.filter((r) => r.kind === "user_message" && r.dir === "mux" && r.seq < before),
            hasMore: false,
            lastSeq: lastSeq(),
          };
        }
        if (params.beforeSeq !== undefined) {
          const { page, hasMore } = newestPage(events, {
            limit: Number(params.limit ?? 400),
            beforeSeq: Number(params.beforeSeq),
            maxBytes: params.maxBytes,
          });
          return { events: page, hasMore, lastSeq: lastSeq() };
        }
        if (typeof params.afterSeq === "number") {
          const newer = events.filter((r) => r.seq > (params.afterSeq as number));
          return { events: newer.slice(0, 5000), hasMore: newer.length > 5000, lastSeq: lastSeq() };
        }
        return { events: [], hasMore: false, lastSeq: lastSeq() };
      }
      default:
        return null;
    }
  };
  const daemon = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request, server) {
      return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
    },
    websocket: {
      maxPayloadLength: 64 * 1024 * 1024,
      open(ws) {
        sockets.add(ws);
      },
      close(ws) {
        sockets.delete(ws);
      },
      message(ws, raw) {
        const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, unknown> };
        if (message.id === undefined) return;
        ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params ?? {}) }));
      },
    },
  });
  const statics = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = new URL(request.url).pathname;
      const file = Bun.file(path.join(dist, pathname === "/" ? "index.html" : pathname));
      return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
    },
  });
  const notify = (method: string, params: unknown) => {
    const text = JSON.stringify({ jsonrpc: "2.0", method, params });
    for (const ws of sockets) ws.send(text);
  };
  const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
    const event: Rec = { sessionId: SESSION, seq: lastSeq() + 1, at: Date.now(), dir, kind, msg };
    events.push(event);
    notify("_acpmux/event", event);
  };
  const setStatus = (status: string) => {
    session.status = status;
    notify("_acpmux/session_changed", { sessionId: SESSION, session: summary(), kind: "status", seq: lastSeq() });
  };
  let streaming: Timer | undefined;
  const stream = (text: string, mode: StreamMode) =>
    new Promise<{ chunks: number; bytes: number; ms: number }>((resolve) => {
      record("mux", "user_message", { text: "Stream the next reply." });
      record("mux", "turn_started", {});
      setStatus("running");
      const started = performance.now();
      let at = 0;
      let sent = 0;
      const finish = () => {
        clearInterval(streaming);
        streaming = undefined;
        record("mux", "turn_result", { status: "completed" });
        setStatus("ready");
        resolve({ chunks: sent, bytes: at, ms: performance.now() - started });
      };
      streaming = setInterval(() => {
        if (performance.now() - started >= mode.seconds * 1000) return finish();
        const piece = text.slice(at % text.length, (at % text.length) + mode.chunkBytes) || text.slice(0, mode.chunkBytes);
        at += piece.length;
        sent += 1;
        record(
          "in",
          "agent_message_chunk",
          { method: "session/update", params: { sessionId: SESSION, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: piece } } } },
        );
      }, mode.everyMs);
    });
  // `scheme`: the link scheme the handshake hands the page. Without it the dev host answers `cmux-dev`, and a
  // dev scheme starts the layout-motion audit (devMotionAudit.ts), which NIGHTLY and Release never run and
  // which spent up to 6 s of a 15 s fling sampling boxes. NIGHTLY's scheme measures the page as it ships.
  const url = `http://127.0.0.1:${statics.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&session=${SESSION}&scheme=cmux-nightly`;
  const close = async () => {
    clearInterval(streaming);
    await statics.stop(true);
    await daemon.stop(true);
  };
  return { url, stream, close, asked };
}
