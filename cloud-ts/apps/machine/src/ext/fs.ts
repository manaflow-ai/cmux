// Files on the machine: list, stat, mkdir, delete, rename as JSON requests; read, write and
// watch as stream channels, so a large file never sits in memory or in one message. Every path
// is resolved against the file root (the machine's home unless CLOUD_TS_FS_ROOT says
// otherwise, e.g. "/" on a real VM) with symlinks followed, and anything outside is refused.
//
// Nothing here touches a path synchronously. A chat's projected folder is an NFS mount whose file server is this
// process (ext/projection-nfs4.ts): a synchronous call into it (realpathSync, statSync) holds this process's one
// thread while the kernel waits for that same thread to answer, so the call, the link, every prompt and every
// ping waited until the mount gave up (cmux#76271: a Files request for a chat's file left its machine "Awake" and
// unreachable). The promise forms run on a worker thread and leave the file server free to answer.

import { watch, type FSWatcher } from "node:fs";
import { lstat, mkdir, open, readdir, readlink, realpath, rename, rm, rmdir, stat } from "node:fs/promises";
import { basename, dirname, isAbsolute, join, resolve, sep } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import {
  FS_NS,
  STREAM_CHUNK,
  type FsDelete,
  type FsEntry,
  type FsList,
  type FsListed,
  type FsRead,
  type FsReadStarted,
  type FsRename,
  type FsWatch,
  type FsWatchBatch,
  type FsWatchEvent,
  type FsWrite,
} from "@cloud-ts/protocol/ext/index";
import { MachineStreams } from "../streams.ts";
import { isProjectedPath } from "./projection.ts";
import type { MachineApi, MachineExt } from "./types.ts";

const streams = new MachineStreams(FS_NS);
const LIST_MAX = 5000;
const enc = new TextEncoder();

function inside(p: string, root: string) {
  return p === root || root === sep || p.startsWith(root.endsWith(sep) ? root : root + sep);
}

function rootOf(api: MachineApi) {
  return realpath(process.env.CLOUD_TS_FS_ROOT || api.home);
}

/** Absolute form of a request path: `~`, `~/x` and relative paths are under the home. */
function absolute(api: MachineApi, p: string): string {
  if (typeof p !== "string" || p.includes("\0")) throw new Error("bad path");
  if (p === "" || p === "~") return resolve(api.home);
  if (p.startsWith("~/")) return resolve(api.home, p.slice(2));
  return isAbsolute(p) ? resolve(p) : resolve(api.home, p);
}

/**
 * The real path a request path names, symlinks followed, refused when it leaves the root.
 * The part that does not exist yet (a file about to be written) is checked through its
 * deepest existing ancestor.
 */
export async function safePath(api: MachineApi, p: string): Promise<string> {
  const root = await rootOf(api);
  let cur = absolute(api, p);
  const tail: string[] = [];
  let real: string;
  for (;;) {
    try {
      real = await realpath(cur);
      break;
    } catch (e) {
      const code = (e as NodeJS.ErrnoException).code;
      if (code !== "ENOENT" && code !== "ENOTDIR") throw e;
      const up = dirname(cur);
      if (up === cur) throw new Error("bad path");
      tail.unshift(basename(cur));
      cur = up;
    }
  }
  const out = tail.length ? join(real, ...tail) : real;
  if (!inside(out, root)) throw new Error(`path is outside the machine's file root: ${p}`);
  return out;
}

/** Like safePath, but names the entry itself (a symlink is not followed): for delete, rename, lstat. */
async function safeEntry(api: MachineApi, p: string, change = true): Promise<string> {
  const abs = absolute(api, p);
  const root = await rootOf(api);
  let real: string | null = null;
  try {
    real = await realpath(abs);
  } catch {}
  if (real === root) {
    if (change) throw new Error("the file root itself cannot be changed");
    return root;
  }
  return join(await safePath(api, dirname(abs)), basename(abs));
}

async function entry(path: string, name = basename(path)): Promise<FsEntry> {
  const st = await lstat(path);
  const type: FsEntry["type"] = st.isSymbolicLink() ? "symlink" : st.isDirectory() ? "dir" : st.isFile() ? "file" : "other";
  const e: FsEntry = { name, path, type, size: st.size, mtime: Math.round(st.mtimeMs), mode: st.mode & 0o7777 };
  if (type === "symlink") e.target = await readlink(path).catch(() => undefined);
  return e;
}

async function list(api: MachineApi, b: FsList): Promise<FsListed> {
  const path = await safePath(api, b.path);
  const names = await readdir(path);
  const truncated = names.length > LIST_MAX;
  const entries = (await Promise.all(names.slice(0, LIST_MAX).map((n) => entry(join(path, n), n).catch(() => null)))).filter(
    (e): e is FsEntry => !!e,
  );
  entries.sort((a, b) => Number(b.type === "dir") - Number(a.type === "dir") || a.name.localeCompare(b.name));
  return { path, entries, truncated };
}

async function read(api: MachineApi, msg: Ext) {
  const b = msg.body as FsRead;
  const path = await safePath(api, b.path);
  const st = await stat(path);
  if (!st.isFile()) throw new Error(`not a file: ${b.path}`);
  const offset = Math.max(0, Math.min(Math.floor(b.offset ?? 0), st.size));
  const length = Math.max(0, Math.min(Math.floor(b.length ?? st.size), st.size - offset));
  const fh = await open(path, "r");
  let cancelled = false;
  const end = streams.open(api, b.chan, () => (cancelled = true));
  api.reply(msg, { path, size: st.size, mtime: Math.round(st.mtimeMs), offset, length } satisfies FsReadStarted);
  try {
    let pos = offset;
    let left = length;
    while (left > 0 && !cancelled) {
      await end.ready(); // the reader's acks pace the disk reads
      const buf = new Uint8Array(Math.min(STREAM_CHUNK, left));
      const { bytesRead } = await fh.read(buf, 0, buf.length, pos);
      if (!bytesRead) break;
      end.write(bytesRead === buf.length ? buf : buf.subarray(0, bytesRead));
      pos += bytesRead;
      left -= bytesRead;
    }
    if (left > 0 && !cancelled) streams.finish(api, b.chan, { error: "file changed while reading" });
    else end.end();
  } catch (e) {
    streams.finish(api, b.chan, { error: (e as Error).message });
  } finally {
    await fh.close().catch(() => {});
  }
}

async function write(api: MachineApi, msg: Ext) {
  const b = msg.body as FsWrite;
  const path = await safePath(api, b.path);
  if (b.mkdirs) await mkdir(dirname(path), { recursive: true });
  // Not in place: readers see the old file or the whole new one, and an aborted upload leaves nothing.
  const tmp = b.append ? path : join(dirname(path), `.${basename(path)}.cloud-ts-${crypto.randomUUID().slice(0, 8)}.part`);
  const fh = await open(tmp, b.append ? "a" : "w", b.mode ?? 0o644);
  let over = false;
  let chain: Promise<void> = Promise.resolve();
  const abort = async (error?: string) => {
    if (over) return;
    over = true;
    await fh.close().catch(() => {});
    if (!b.append) await rm(tmp, { force: true }).catch(() => {});
    if (error) streams.finish(api, b.chan, { error });
  };
  const end = streams.open(api, b.chan, () => void (chain = chain.then(() => abort())));
  end.onData(
    (d) => {
      chain = chain.then(async () => {
        if (over) return;
        try {
          for (let at = 0; at < d.length; ) at += (await fh.write(d, at, d.length - at)).bytesWritten;
          end.consume(d.length); // ack only what is on disk
        } catch (e) {
          await abort((e as Error).message);
        }
      });
    },
    () => {
      chain = chain.then(async () => {
        if (over) return;
        try {
          await fh.close();
          if (!b.append) await rename(tmp, path);
          over = true;
          streams.finish(api, b.chan, { path, size: (await stat(path)).size });
        } catch (e) {
          await abort((e as Error).message);
        }
      });
    },
  );
  api.reply(msg, { path });
}

async function watchPath(api: MachineApi, msg: Ext) {
  const b = msg.body as FsWatch;
  const path = await safePath(api, b.path);
  const isDir = (await stat(path)).isDirectory();
  const pending = new Map<string, string>();
  let timer: Timer | null = null;
  let overflow = false;
  let w: FSWatcher | null = null;
  const end = streams.open(api, b.chan, () => {
    w?.close();
    if (timer) clearTimeout(timer);
  });
  const known = new Set<string>();
  const flush = async () => {
    timer = null;
    const batch = [...pending];
    pending.clear();
    const events: FsWatchEvent[] = [];
    for (const [p, ev] of batch) {
      const e = await entry(p).catch(() => null);
      if (!e) {
        known.delete(p);
        events.push({ kind: "delete", path: p });
        continue;
      }
      // The OS only says "something happened here" (macOS reports an append as a rename). A path
      // is new when this watch has not seen it and the file was born just now.
      const born = (await lstat(p).catch(() => null))?.birthtimeMs ?? 0;
      const fresh = !known.has(p) && (born ? Date.now() - born < 2000 : ev === "rename");
      if (known.size > 50_000) known.clear();
      known.add(p);
      events.push({ kind: fresh ? "create" : "modify", path: p, type: e.type, size: e.size, mtime: e.mtime });
    }
    if (!streams.has(b.chan)) return;
    // A viewer that stopped reading gets one overflow marker instead of an unbounded queue.
    if (end.buffered > 256 * 1024) {
      overflow = true;
      return;
    }
    const out: FsWatchBatch = overflow ? { events, overflow: true } : { events };
    overflow = false;
    end.write(enc.encode(`${JSON.stringify(out)}\n`));
  };
  // fs.watch has no promise form: it is set up right after the stat above, while the kernel still holds what that
  // stat looked up, so it asks the mount's server nothing on this thread. On Linux, `recursive: true` walks
  // subdirectories synchronously to attach inotify watches, which would self-deadlock on a projected folder served
  // by this thread (cmux#76271), so keep projected watches non-recursive there.
  const recursive = !!b.recursive && isDir && !(process.platform === "linux" && isProjectedPath(path));
  w = watch(path, { recursive }, (ev, name) => {
    const p = isDir && name ? join(path, name.toString()) : path;
    if (basename(p).includes(".cloud-ts-") && p.endsWith(".part")) return; // our own upload temp files
    pending.set(p, pending.get(p) === "rename" ? "rename" : ev);
    if (!timer) timer = setTimeout(() => void flush(), 50);
  });
  w.on("error", (e) => streams.finish(api, b.chan, { error: (e as Error).message }));
  end.onData((d) => end.consume(d.length));
  api.reply(msg, { path });
}

export const fsExt: MachineExt = {
  ns: FS_NS,
  async handle(msg, api) {
    switch (msg.type) {
      case "list":
        return api.reply(msg, await list(api, msg.body as FsList));
      case "stat":
        return api.reply(msg, await entry(await safeEntry(api, (msg.body as { path: string }).path, false)));
      case "mkdir": {
        const path = await safePath(api, (msg.body as { path: string }).path);
        await mkdir(path, { recursive: true });
        return api.reply(msg, await entry(path));
      }
      case "delete": {
        const b = msg.body as FsDelete;
        const path = await safeEntry(api, b.path);
        const st = await lstat(path);
        if (st.isDirectory() && !b.recursive) await rmdir(path);
        else await rm(path, { recursive: st.isDirectory() });
        return api.reply(msg, { ok: true });
      }
      case "rename": {
        const b = msg.body as FsRename;
        const from = await safeEntry(api, b.from);
        const to = await safeEntry(api, b.to);
        if (!b.overwrite && (await lstat(to).catch(() => null))) throw new Error(`already exists: ${b.to}`);
        await rename(from, to);
        return api.reply(msg, await entry(to));
      }
      case "read":
        return read(api, msg);
      case "write":
        return write(api, msg);
      case "watch":
        return watchPath(api, msg);
      case "close":
        return streams.closed((msg.body as { chan: number }).chan);
      default:
        if (msg.id) api.reply(msg, { error: `unknown fs request ${msg.type}` });
    }
  },
  handleBin: (payload) => streams.feed(payload),
  shutdown: () => streams.closeAll(),
};
