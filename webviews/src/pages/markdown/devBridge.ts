// Dev server only (/markdown, dev-server/plugins.ts): a stand-in for the app's cmuxPage bridge, so
// the markdown page runs unchanged in a plain browser. Calls go to POST /__cmux-markdown/op, where
// the server implements the host ops (host.ts) on the `?file=` file. Two app roles are played here:
// the file watcher (`cmux.markdown.changes`, from the server's hot-update event) and the key
// dispatcher, which turns Cmd-S into the `save` page command. With `?pick` the page starts with no
// file (the empty state, src/viewer-empty): `cmux.markdown.chooseFile` shows the in-page fallback
// picker, and the file `cmux.markdown.open` answers becomes the bridge's file. Nothing here ships.
// DESKTOP-FEEL (R139): the dev bridge runs before main.tsx, so it loads the desktop layer first too.
import "../shared/desktop";
import { PAGE_COMMAND } from "../shared/pageStreams";
import { RECEIVE_NAME } from "../shared/pageClient";
import { MARKDOWN_ANNOTATE_OP, MARKDOWN_ANNOTATIONS_STREAM, MARKDOWN_CHANGES, MARKDOWN_LOOK } from "./host";
import { devOp, showDevPicker } from "../../viewer-empty/dev";
import { MARKDOWN_CHOOSE_FILE_OP, MARKDOWN_OPEN_OP, MARKDOWN_RECENTS_OP } from "../../viewer-empty/ops";
// Bun's types also declare import.meta.hot (with argument-less listeners); these listeners are Vite's.
import type { ViteHotContext } from "vite/types/hot.d.ts";

type Envelope = { t: string; id?: number; op?: string; params?: unknown; stream?: string; sub?: number };

// The file the page shows: the `?file=` it opened with, then each file it opens or follows a link to.
let file = new URLSearchParams(location.search).get("file") ?? "";
const picking = new URLSearchParams(location.search).has("pick");
const MAX_DEV_STREAMS = 256;
const streams = new Map<string, number>();
const seqs = new Map<number, number>();
let nextSub = 1;

function emit(stream: string, data: unknown): void {
  const sub = streams.get(stream);
  if (sub === undefined) return;
  const seq = (seqs.get(sub) ?? 0) + 1;
  if (!seqs.has(sub) && seqs.size >= MAX_DEV_STREAMS) {
    const oldestSub = seqs.keys().next().value;
    if (oldestSub !== undefined) seqs.delete(oldestSub);
  }
  seqs.set(sub, seq);
  const receive = (globalThis as unknown as Record<string, (message: unknown) => void>)[RECEIVE_NAME];
  receive?.({ t: "ev", sub, seq, data });
}

async function op(name: string, params: unknown): Promise<{ ok: boolean; body: Record<string, unknown> }> {
  const response = await fetch("/__cmux-markdown/op", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ file, op: name, params }),
  });
  return { ok: response.ok, body: (await response.json()) as Record<string, unknown> };
}

async function postMessage(message: Envelope): Promise<unknown> {
  if (message.t === "sub" && message.stream) {
    const prevSub = streams.get(message.stream);
    if (prevSub !== undefined) {
      streams.delete(message.stream);
      seqs.delete(prevSub);
    } else if (streams.size >= MAX_DEV_STREAMS) {
      const oldest = streams.entries().next().value;
      if (oldest !== undefined) {
        streams.delete(oldest[0]);
        seqs.delete(oldest[1]);
      }
    }
    const sub = nextSub++;
    streams.set(message.stream, sub);
    return { t: "ok", id: message.id, value: { sub } };
  }
  if (message.t === "unsub") {
    if (typeof message.sub === "number") {
      seqs.delete(message.sub);
      for (const [name, id] of streams) {
        if (id === message.sub) {
          streams.delete(name);
          break;
        }
      }
    }
    return null;
  }
  if (message.t !== "call" || !message.op) return null;
  if (picking && !file && message.op === "cmux.markdown.config")
    return { t: "ok", id: message.id, value: { pick: true } };
  if (message.op === MARKDOWN_CHOOSE_FILE_OP) {
    const start = (message.params as { start?: unknown } | undefined)?.start;
    return {
      t: "ok",
      id: message.id,
      value: await showDevPicker("file", { start: typeof start === "string" ? start : null }),
    };
  }
  if (message.op === MARKDOWN_ANNOTATE_OP) return { t: "ok", id: message.id, value: playChat(message.params) };
  if (message.op === MARKDOWN_RECENTS_OP) {
    try {
      return { t: "ok", id: message.id, value: await devOp("/__cmux-viewer/op", MARKDOWN_RECENTS_OP, {}) };
    } catch (error) {
      return { t: "err", id: message.id, code: "cmux.page.failed", message: String(error) };
    }
  }
  const { ok, body } = await op(message.op, message.params ?? {});
  if (ok && message.op === MARKDOWN_OPEN_OP && typeof body.path === "string") {
    // The opened file is the page's file from now on, as the app's host keeps it.
    file = body.path;
    history.replaceState(null, "", `/markdown?file=${encodeURIComponent(file)}`);
  }
  if (!ok)
    return { t: "err", id: message.id, code: body.code, message: body.message ?? body.code, details: body.details };
  if (message.op === "cmux.markdown.openLink" && typeof body.url === "string") {
    window.open(body.url, "_blank", "noopener");
  }
  return { t: "ok", id: message.id, value: body };
}

// The chat that opened the file: it keeps the page's annotations as its draft does and sends them
// back on the annotations stream after each change. A send drops one, as the chat takes it.
let chatDraft: { id: string }[] = [];
function playChat(params: unknown): Record<string, never> {
  const change = (params as { change?: { op?: string; id?: string; annotation?: { id: string } } } | null)?.change;
  const id = change?.op === "remove" ? change.id : change?.annotation?.id;
  if (!change || !id) return {};
  const put = change.op === "put" ? change.annotation : undefined;
  if (!put) chatDraft = chatDraft.filter((item) => item.id !== id);
  else if (chatDraft.some((item) => item.id === id)) chatDraft = chatDraft.map((item) => (item.id === id ? put : item));
  else chatDraft = [...chatDraft, put];
  const list = { annotations: chatDraft };
  queueMicrotask(() => emit(MARKDOWN_ANNOTATIONS_STREAM, list));
  return {};
}

(window as unknown as { webkit: unknown }).webkit = { messageHandlers: { cmuxPage: { postMessage } } };

// The app's key dispatcher: Cmd-S, Cmd-[, Cmd-] and Cmd-K become page commands, never page key
// handlers.
const DEV_COMMANDS: Record<string, string> = { s: "save", "[": "back", "]": "forward", k: "link" };
addEventListener(
  "keydown",
  (event: KeyboardEvent) => {
    const command = DEV_COMMANDS[event.key.toLowerCase()];
    if (event.metaKey && !event.shiftKey && !event.altKey && !event.ctrlKey && command) {
      event.preventDefault();
      emit(PAGE_COMMAND, { command });
    }
  },
  true,
);

// The file watcher: the server reports a change of a watched file; the page gets its new text.
if (import.meta.hot) {
  // The settings watcher: cmux.json's `markdown` section or markdown/theme.css changed.
  (import.meta.hot as unknown as ViteHotContext).on("cmux-markdown:look", (look: unknown) => emit(MARKDOWN_LOOK, look));
  (import.meta.hot as unknown as ViteHotContext).on("cmux-markdown:content", async (changed: { file: string }) => {
    const { body } = await op("cmux.markdown.read", {});
    if (!file || !changed.file.endsWith(file.replace(/^.*\//, ""))) return;
    emit(
      MARKDOWN_CHANGES,
      body.deleted ? { path: changed.file, hash: null, deleted: true } : { path: changed.file, ...body },
    );
  });
}
