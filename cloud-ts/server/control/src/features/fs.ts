import {
  FS_NS,
  STREAM_WINDOW,
  type FsReadStarted,
  type FsWritten,
} from "@cloud-ts/protocol/ext/index";
import { hubFor, json, machineFor } from "../streams.ts";
import type { Feature, FeatureCtx, RequestCtx, RouteRequest, Routes } from "./types.ts";

// Files on a machine, over HTTP. The machine does the work and the path checks
// (apps/machine/src/ext/fs.ts); contents cross the control plane as a flow-controlled stream
// in both directions, so a download or upload of any size uses a bounded amount of memory.
//
//   GET    /v1/machines/:id/files/list?path=      FsListed
//   GET    /v1/machines/:id/files/stat?path=      FsEntry
//   GET    /v1/machines/:id/files/content?path=   the bytes (Range or offset/length; download=1 for a save dialog)
//   PUT    /v1/machines/:id/files/content?path=   upload the request body (append=1, mkdirs=1)
//   POST   /v1/machines/:id/files/mkdir | delete | rename    { path } | { path, recursive } | { from, to, overwrite }
//   GET    /v1/machines/:id/files/watch?path=&recursive=1    server-sent events, one FsWatchBatch each

const hubOf = hubFor(FS_NS);
const enc = new TextEncoder();

function status(e: unknown): number {
  const m = (e as Error).message;
  if (/ENOENT|no such file/i.test(m)) return 404;
  if (/outside the machine's file root|EACCES|EPERM|cannot be changed/.test(m)) return 403;
  return 400;
}
const fail = (e: unknown) => json({ error: (e as Error).message }, status(e));

async function download(ctx: FeatureCtx, id: string, req: RouteRequest, rc: RequestCtx): Promise<Response> {
  const q = rc.url.searchParams;
  let offset = q.has("offset") ? Number(q.get("offset")) : undefined;
  let length = q.has("length") ? Number(q.get("length")) : undefined;
  const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.get("range") ?? "");
  if (range) {
    offset = Number(range[1]);
    length = range[2] ? Number(range[2]) - offset + 1 : undefined;
  }
  const s = hubOf(ctx).openLocal(id);
  // The body pulls: bytes are acked to the machine only as the HTTP client takes them.
  let pending = 0;
  let ctl!: ReadableStreamDefaultController<Uint8Array>;
  const ack = () => {
    if (pending && (ctl.desiredSize ?? 0) > 0) {
      s.end.consume(pending);
      pending = 0;
    }
  };
  const body = new ReadableStream<Uint8Array>(
    {
      start(c) {
        ctl = c;
        s.end.onData(
          (d) => {
            c.enqueue(new Uint8Array(d));
            pending += d.length;
            ack();
          },
          () => {
            c.close();
            s.close();
          },
        );
        void s.closed.then((b) => {
          if (typeof b.error === "string") c.error(new Error(b.error));
        });
      },
      pull: ack,
      cancel: () => s.close(),
    },
    new ByteLengthQueuingStrategy({ highWaterMark: STREAM_WINDOW / 2 }),
  );
  let info: FsReadStarted;
  try {
    info = await ctx.requestMachine<FsReadStarted>(id, FS_NS, "read", { path: q.get("path") ?? "", chan: s.chan, offset, length }, 30_000);
  } catch (e) {
    s.close();
    return fail(e);
  }
  const partial = info.length !== info.size;
  const headers: Record<string, string> = {
    "content-type": "application/octet-stream",
    "content-length": String(info.length),
    "accept-ranges": "bytes",
    "last-modified": new Date(info.mtime).toUTCString(),
    "x-file-size": String(info.size),
  };
  if (partial) headers["content-range"] = `bytes ${info.offset}-${info.offset + info.length - 1}/${info.size}`;
  if (q.get("download")) headers["content-disposition"] = `attachment; filename*=UTF-8''${encodeURIComponent(info.path.split("/").pop() ?? "file")}`;
  return new Response(body, { status: partial ? 206 : 200, headers });
}

async function upload(ctx: FeatureCtx, id: string, req: RouteRequest, rc: RequestCtx): Promise<Response> {
  const q = rc.url.searchParams;
  const s = hubOf(ctx).openLocal(id);
  try {
    await ctx.requestMachine(id, FS_NS, "write", { path: q.get("path") ?? "", chan: s.chan, append: q.has("append"), mkdirs: q.has("mkdirs") }, 30_000);
  } catch (e) {
    s.close();
    return fail(e);
  }
  let over = false;
  void s.closed.then(() => (over = true));
  try {
    if (req.body) {
      for await (const chunk of req.body as unknown as AsyncIterable<Uint8Array>) {
        if (over) break; // the machine gave up (disk full, …): its close carries the reason
        // The machine acks what it has written; a full window holds the request body back.
        if (!s.end.write(chunk)) await Promise.race([s.end.ready(), s.closed]);
      }
    }
  } catch (e) {
    s.close(); // the upload was cut off: the machine drops its temp file
    return json({ error: `upload interrupted: ${(e as Error).message}` }, 400);
  }
  s.end.end();
  const r = (await s.closed) as FsWritten;
  return r.error ? fail(new Error(r.error)) : json({ ok: true, path: r.path, size: r.size });
}

async function watch(ctx: FeatureCtx, id: string, rc: RequestCtx): Promise<Response> {
  const q = rc.url.searchParams;
  const s = hubOf(ctx).openLocal(id);
  let beat: Timer | null = null;
  const dec = new TextDecoder();
  let rest = "";
  const body = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(enc.encode(": watching\n\n"));
      // Keeps the response alive through idle timeouts between events.
      beat = setInterval(() => c.enqueue(enc.encode(": \n\n")), 5000);
      s.end.onData((d) => {
        const lines = (rest + dec.decode(d, { stream: true })).split("\n");
        rest = lines.pop() ?? "";
        for (const l of lines) if (l) c.enqueue(enc.encode(`data: ${l}\n\n`));
        s.end.consume(d.length);
      });
      void s.closed.then((b) => {
        if (beat) clearInterval(beat);
        if (b.local) return;
        if (typeof b.error === "string") c.enqueue(enc.encode(`event: error\ndata: ${JSON.stringify({ error: b.error })}\n\n`));
        c.close();
      });
    },
    cancel: () => s.close(),
  });
  try {
    await ctx.requestMachine(id, FS_NS, "watch", { path: q.get("path") ?? "", chan: s.chan, recursive: q.has("recursive") }, 30_000);
  } catch (e) {
    s.close();
    return fail(e);
  }
  return new Response(body, { headers: { "content-type": "text/event-stream", "cache-control": "no-store" } });
}

export const fsFeature: Feature = {
  name: "fs",
  // Bun only: the relay keeps each open stream (channel map, flow-control counters) in memory.
  runtimes: ["bun"],
  binNs: FS_NS,
  routes(ctx): Routes {
    /** Access check (and resume), then the handler. */
    const on =
      (h: (id: string, req: RouteRequest, rc: RequestCtx) => Promise<Response>) =>
      async (req: RouteRequest, rc: RequestCtx): Promise<Response> => {
        const id = req.params.id!;
        if (!(await machineFor(ctx, id, rc.principal))) return json({ error: "not found" }, 404);
        return h(id, req, rc);
      };
    const call = (type: string, body: (req: RouteRequest, rc: RequestCtx) => unknown | Promise<unknown>) =>
      on(async (id, req, rc) => {
        try {
          return json(await ctx.requestMachine(id, FS_NS, type, await body(req, rc), 60_000));
        } catch (e) {
          return fail(e);
        }
      });
    const path = (_req: RouteRequest, rc: RequestCtx) => ({ path: rc.url.searchParams.get("path") ?? "" });
    return {
      "GET /v1/machines/:id/files/list": call("list", path),
      "GET /v1/machines/:id/files/stat": call("stat", path),
      "POST /v1/machines/:id/files/mkdir": call("mkdir", (req) => req.json()),
      "POST /v1/machines/:id/files/delete": call("delete", (req) => req.json()),
      "POST /v1/machines/:id/files/rename": call("rename", (req) => req.json()),
      "GET /v1/machines/:id/files/content": on((id, req, rc) => download(ctx, id, req, rc)),
      "PUT /v1/machines/:id/files/content": on((id, req, rc) => upload(ctx, id, req, rc)),
      "GET /v1/machines/:id/files/watch": on((id, _req, rc) => watch(ctx, id, rc)),
    };
  },
  onMachineBin: (machineId, payload, ctx) => hubOf(ctx).onMachineBin(machineId, payload),
  onMachineExt(machineId, msg, ctx) {
    if (msg.ns === FS_NS) hubOf(ctx).onMachineExt(machineId, msg);
  },
};
