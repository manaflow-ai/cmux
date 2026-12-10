// Files on a machine. Metadata calls are JSON Ext requests; contents and watch events are
// stream channels (see bin.ts). Paths are absolute, or relative to the machine's home (`~/x`
// and `x` both mean home/x), and must stay inside the machine's file root.

export const FS_NS = "fs";

export type FsEntry = {
  name: string;
  path: string; // absolute on the machine
  type: "file" | "dir" | "symlink" | "other";
  size: number;
  mtime: number; // ms
  mode: number;
  target?: string; // symlink target
};

export type FsList = { path: string };
export type FsListed = { path: string; entries: FsEntry[]; truncated: boolean };
export type FsStat = { path: string };
export type FsMkdir = { path: string };
export type FsDelete = { path: string; recursive?: boolean };
export type FsRename = { from: string; to: string; overwrite?: boolean };

/** `read`: the answer comes first, then `length` bytes on `chan`, then END. */
export type FsRead = { path: string; chan: number; offset?: number; length?: number };
export type FsReadStarted = { path: string; size: number; mtime: number; offset: number; length: number };

/**
 * `write`: bytes on `chan`, then END. The machine writes a temp file next to the target and
 * renames it into place, then closes the channel with the result (`append` writes in place).
 */
export type FsWrite = { path: string; chan: number; append?: boolean; mkdirs?: boolean; mode?: number };
export type FsWritten = { chan: number; path?: string; size?: number; error?: string };

/** `watch`: newline-delimited `FsWatchBatch` JSON on `chan` until the channel is closed. */
export type FsWatch = { path: string; chan: number; recursive?: boolean };
export type FsWatchEvent = { kind: "create" | "modify" | "delete"; path: string; type?: FsEntry["type"]; size?: number; mtime?: number };
export type FsWatchBatch = { events: FsWatchEvent[]; overflow?: boolean };
