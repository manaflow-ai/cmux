import { statfsSync } from "node:fs";
import type { P9Node } from "./projection-9p.ts";

// The rest of a projected folder, brought to this machine behind the chat (projection.ts).
//
// A projected folder starts at once because nothing is fetched until it is read. Left at that, every
// first read stays a round trip to the person's computer for the whole life of the chat, and whatever
// was never read fails with EIO the moment that computer sleeps or closes its lid. So once the chat is
// running, the hydrator walks the folder and fetches what is not here yet into the same cache the
// reads fill: the folder ends up local, reads stop costing a round trip, and a computer that goes away
// takes nothing with it. (The first Cloud did the same: cmux-projection's overlay_bulk.rs.)
//
// It never competes with the chat:
// - it begins only after the folder was first used (the session is up) or a minute passed, and works
//   only while the file server has been quiet for `quietMs`: use by the chat stops it before its next
//   question. Quiet is not silent: an agent that is doing nothing still looks at its folder a few times
//   a second (Claude Code asks for the attributes of its settings and of git's HEAD about four times a
//   second, for as long as it lives), and counting that as use left the rest of the folder on the
//   person's computer for good. So use is more than `idleRate` calls a second;
// - it asks one question at a time (the tree keeps twelve slots; the other eleven stay the reader's),
//   and no faster than `rate` bytes a second;
// - it stops listing new directories at 70% of the tree's entry cap (`nodeCap`): past the cap the tree
//   forgets directories, and a forgotten file's bytes are of no use to the name when it comes back. A
//   folder bigger than that stays read-on-demand past what was walked (`partial: nodes`).
//
// Order: the folder's own files first, then git's objects (packs: big, and read by offset only when
// git needs history), then dependency and build output (`node_modules`, `target`, ...), which is the
// most bytes and the least read. Each tier is walked whole before the next, so a cap is spent on what
// matters most. Nothing is left out by name: files whose names say they hold a credential never reach
// here at all (the person's computer leaves them out of every listing, as for a copied folder).
//
// Caps: `CLOUD_TS_PROJECTION_HYDRATE_BYTES` in all (8 GiB), and the disk is never filled past
// headroom (2 GiB or a tenth of it, whichever is more). Nothing fetched is ever dropped to make room.
//
// While the computer is away the walk waits, asks every ten seconds whether it is back, and goes on
// from where it stopped. A file that changes on the computer loses its bytes here (`dropBytes`); when
// the tree learns of a change the folder is walked again, which costs nothing for what is unchanged,
// and the file is fetched in its new version.
//
// `CLOUD_TS_PROJECTION_HYDRATE=0` turns all of it off.

/** What the hydrator needs of a `ProjectedTree`. */
export interface HydratedTree {
  readonly root: P9Node;
  readonly cap: number;
  readonly stats: { nodes: number; changed: number };
  children(dir: P9Node): Promise<Map<string, P9Node>>;
  isAway(): boolean;
  /** True while foreground walks, listings, relists, or reads are active or ran within `quietMs`. */
  busy?(quietMs: number): boolean;
  askNow(): Promise<void>;
  attached(node: P9Node): boolean;
  listed(dir: P9Node): boolean;
  missing(file: P9Node): number;
  fill(files: readonly P9Node[], budget: number): Promise<boolean>;
}

export type HydrateState = "off" | "waiting" | "running" | "paused" | "away" | "done" | "partial";
export type HydrateStats = {
  state: HydrateState;
  /** Why a pass ended before the folder was all here: the byte cap, the disk, or the tree's entry cap. */
  reason?: "bytes" | "disk" | "nodes";
  /** Files made whole here, bytes fetched, directories walked, files given up on, walks of the folder. */
  files: number;
  bytes: number;
  dirs: number;
  skipped: number;
  passes: number;
};

export type HydrateOptions = {
  /** Where the tree keeps fetched bytes: the disk that is measured. */
  cacheDir: string;
  /** The file server's count of calls: it moves when the kernel (the chat) uses the folder. */
  ops: () => number;
  env?: Record<string, string | undefined>;
  log?: (line: string) => void;
  /** True while the machine is parked ahead of a provider pause: stop all outbound fetches until unparked. */
  parked?: () => boolean;
  waitUnpark?: () => Promise<void>;
  /** For tests. */
  disk?: () => { free: number; total: number };
  sleep?: (ms: number) => Promise<void>;
  startMaxMs?: number;
  quietMs?: number;
  pollMs?: number;
  /** Calls a second the file server sees from an agent that is only waiting: at or under it the folder is quiet. */
  idleRate?: number;
  awayRetryMs?: number;
  retryMs?: number;
  maintainMs?: number;
};

const MIB = 1024 * 1024;
const DEFAULT_BYTES = 8 * 1024 * MIB;
const DEFAULT_RATE = 8 * MIB;
const DISK_HEADROOM = 2 * 1024 * MIB;
/** A file this small comes with others in one question; a bigger one is fetched by itself, a piece at a time. */
const SMALL = 256 * 1024;
const BATCH_FILES = 500;
const BATCH_BYTES = 2 * MIB;
const PIECE = 4 * MIB;
/** A file is tried this often before it is left to whoever reads it (it cannot be read there, or keeps changing). */
const TRIES = 2;
/** Calls a second (every operation of a compound counts): an idle Claude Code is about 7, `git status` thousands. */
const IDLE_RATE = 30;
/** Dependency and build output: fetched last (the same names projection.ts never fetches ahead). */
const LAST = new Set(["node_modules", "target", "dist", "build", "out", ".next", ".turbo", ".cache", "DerivedData", "Pods", ".build", ".venv", "venv", "__pycache__", ".gradle"]);

/** Which pass a directory named `name` inside `parts` belongs to, given its parent's: 0 the folder's own files, 1 git's objects, 2 dependency and build output. */
export function hydrateTier(parts: readonly string[], name: string, parent: number): number {
  if (parent === 2 || LAST.has(name)) return 2;
  if (parent === 1 || ((name === "objects" || name === "lfs") && parts.includes(".git"))) return 1;
  return 0;
}

const off = (v: string | undefined) => v !== undefined && /^(0|off|false|no)$/i.test(v.trim());
const amount = (v: string | undefined, otherwise: number) => {
  const n = Number(v);
  return v !== undefined && v.trim() !== "" && Number.isFinite(n) && n >= 0 ? n : otherwise;
};

export function hydrateSettings(env: Record<string, string | undefined> = process.env) {
  return {
    on: !off(env.CLOUD_TS_PROJECTION_HYDRATE),
    maxBytes: amount(env.CLOUD_TS_PROJECTION_HYDRATE_BYTES, DEFAULT_BYTES),
    /** Bytes a second; 0: as fast as one question at a time goes. */
    rate: amount(env.CLOUD_TS_PROJECTION_HYDRATE_RATE, DEFAULT_RATE),
  };
}

type Dir = { dir: P9Node; parts: string[] };
type End = "done" | "bytes" | "disk" | "nodes" | "stopped";

export type Hydration = { stop(): void; stats(): HydrateStats; /** Ends when the hydrator has stopped for good (for tests). */ done: Promise<void> };

/** Begins bringing the rest of `tree` here, behind whatever uses it. */
export function startHydration(tree: HydratedTree, o: HydrateOptions): Hydration {
  const set = hydrateSettings(o.env);
  const stats: HydrateStats = { state: set.on ? "waiting" : "off", files: 0, bytes: 0, dirs: 0, skipped: 0, passes: 0 };
  if (!set.on) return { stop() {}, stats: () => ({ ...stats }), done: Promise.resolve() };

  let stopped = false;
  const wake: (() => void)[] = [];
  const sleep =
    o.sleep ??
    ((ms: number) =>
      new Promise<void>((r) => {
        const t = setTimeout(r, ms);
        (t as { unref?: () => void }).unref?.();
        wake.push(() => (clearTimeout(t), r()));
      }));
  const quietMs = o.quietMs ?? 2000;
  const pollMs = o.pollMs ?? 500;
  const awayRetryMs = o.awayRetryMs ?? 10_000;
  const retryMs = o.retryMs ?? 2000;
  const maintainMs = o.maintainMs ?? 30_000;
  const disk =
    o.disk ??
    (() => {
      try {
        const s = statfsSync(o.cacheDir);
        return { free: Number(s.bavail) * Number(s.bsize), total: Number(s.blocks) * Number(s.bsize) };
      } catch {
        return { free: Number.POSITIVE_INFINITY, total: 0 }; // cannot be measured: the byte cap alone holds
      }
    });
  const tries = new WeakMap<P9Node, number>();

  const idleRate = o.idleRate ?? IDLE_RATE;
  let lastOps = o.ops();
  let lastAt = performance.now();
  // The folder counts as just used when the hydrator begins: its first question waits for a quiet `quietMs` too.
  let usedAt = lastAt;
  /** True once the chat is not using the folder and the computer answers; false when stopped. */
  const gate = async (): Promise<boolean> => {
    for (;;) {
      if (stopped) return false;
      if (o.parked?.()) {
        stats.state = "paused";
        await (o.waitUnpark ? Promise.race([o.waitUnpark(), new Promise<void>((r) => wake.push(r))]) : sleep(pollMs));
        continue;
      }
      if (tree.isAway()) {
        stats.state = "away";
        await sleep(awayRetryMs);
        if (stopped) return false;
        await tree.askNow().catch(() => {});
        continue;
      }
      const ops = o.ops();
      const now = performance.now();
      // Measured over at least one poll: the gate is also asked between two questions, any time apart.
      if (now - lastAt >= pollMs) {
        if (ops - lastOps > (idleRate * (now - lastAt)) / 1000) usedAt = now;
        lastOps = ops;
        lastAt = now;
      }
      // Yield whenever foreground directory opens, listings, relists, or reads are active or recent:
      // a WAN-latency-bound `find` or `git status` can dip below `idleRate` ops/sec while waiting on RTTs.
      if (tree.busy?.(quietMs)) usedAt = now;
      if (now - usedAt < quietMs) {
        stats.state = "paused";
        await sleep(pollMs);
        continue;
      }
      stats.state = "running";
      return true;
    }
  };

  const room = (need: number): End | null => {
    if (stats.bytes + need > set.maxBytes) return "bytes";
    const d = disk();
    if (d.free - need < Math.max(DISK_HEADROOM, d.total / 10)) return "disk";
    return null;
  };

  const pace = async (got: number, since: number) => {
    if (!set.rate || got <= 0) return;
    const wait = (got / set.rate) * 1000 - (performance.now() - since);
    if (wait > 1) await sleep(wait);
  };

  const left = (files: readonly P9Node[]) => {
    let n = 0;
    for (const f of files) if (tree.attached(f)) n += tree.missing(f);
    return n;
  };

  /** One question's worth of `files` (or one piece of a big file), asked until the computer answers. */
  const fetch = async (files: P9Node[], budget: number): Promise<End | null> => {
    for (let failed = 0; ; ) {
      if (!(await gate())) return "stopped";
      const before = left(files);
      if (!before) return null;
      const full = room(Math.min(before, budget));
      if (full) return full;
      const t0 = performance.now();
      const ok = await tree.fill(files, budget).catch(() => false);
      const got = Math.max(0, before - left(files));
      stats.bytes += got;
      if (ok) {
        await pace(got, t0);
        return null;
      }
      if (o.parked?.()) continue;
      // No answer: the computer is away (the next gate waits for it), or only this question was lost.
      await tree.askNow().catch(() => {});
      if (tree.isAway()) continue;
      if (++failed >= 3) return null;
      await sleep(retryMs);
    }
  };

  const settle = (files: P9Node[]) => {
    for (const f of files) {
      if (!tree.attached(f)) continue;
      if (!tree.missing(f)) stats.files++;
      else {
        const n = (tries.get(f) ?? 0) + 1;
        tries.set(f, n);
        if (n >= TRIES) stats.skipped++;
      }
    }
  };

  const fillDir = async (files: P9Node[]): Promise<End | null> => {
    let batch: P9Node[] = [];
    let bytes = 0;
    const flush = async () => {
      if (!batch.length) return null;
      const b = batch;
      batch = [];
      bytes = 0;
      const end = await fetch(b, Number.POSITIVE_INFINITY);
      if (!end) settle(b);
      return end;
    };
    for (const f of files) {
      if (f.size > SMALL) continue;
      if (batch.length >= BATCH_FILES || (batch.length && bytes + f.size > BATCH_BYTES)) {
        const end = await flush();
        if (end) return end;
      }
      batch.push(f);
      bytes += f.size;
    }
    const end = await flush();
    if (end) return end;
    for (const f of files) {
      if (f.size <= SMALL) continue;
      // A piece at a time: the gate, the caps and the pace are looked at between them.
      for (;;) {
        if (!tree.attached(f)) break;
        const before = tree.missing(f);
        if (!before) break;
        const stop = await fetch([f], PIECE);
        if (stop) return stop;
        if (tree.attached(f) && tree.missing(f) >= before) break; // nothing came: left to whoever reads it
      }
      settle([f]);
    }
    return null;
  };

  const pass = async (): Promise<End> => {
    stats.passes++;
    const limit = tree.cap * 0.7;
    let partial = false;
    const tiers: Dir[][] = [[{ dir: tree.root, parts: [] }], [], []];
    for (let t = 0; t < tiers.length; t++) {
      const stack = tiers[t]!;
      while (stack.length) {
        if (!(await gate())) return "stopped";
        const at = stack.pop()!;
        if (!tree.attached(at.dir)) continue;
        if (!tree.listed(at.dir) && tree.stats.nodes >= limit) {
          partial = true;
          continue;
        }
        let kids: Map<string, P9Node>;
        try {
          kids = await tree.children(at.dir);
        } catch {
          if (o.parked?.()) {
            stack.push(at);
            continue;
          }
          // The computer did not answer: asked again once it is back. A directory that cannot be read there is left.
          await tree.askNow().catch(() => {});
          if (tree.isAway()) stack.push(at);
          continue;
        }
        stats.dirs++;
        const files: P9Node[] = [];
        for (const [name, k] of kids) {
          if (k.t === "d") tiers[Math.max(t, hydrateTier(at.parts, name, t))]!.push({ dir: k, parts: [...at.parts, name] });
          else if (k.t === "f" && (tries.get(k) ?? 0) < TRIES && tree.missing(k) > 0) files.push(k);
        }
        if (!files.length) continue;
        const end = await fillDir(files);
        if (end) return end;
      }
    }
    return partial ? "nodes" : "done";
  };

  const done = (async () => {
    // The session comes up right after the folder is shown: its first use of the folder, or a minute, is the start.
    const t0 = performance.now();
    const ops0 = o.ops();
    const startMaxMs = o.startMaxMs ?? 60_000;
    while (!stopped && o.ops() === ops0 && performance.now() - t0 < startMaxMs) await sleep(pollMs);
    while (!stopped) {
      const end = await pass();
      if (end === "stopped") return;
      stats.state = end === "done" ? "done" : "partial";
      if (end === "done") delete stats.reason;
      else stats.reason = end;
      o.log?.(`projection hydrate: ${stats.state}${stats.reason ? ` (${stats.reason})` : ""}, ${stats.files} files, ${Math.round(stats.bytes / MIB)} MiB, ${stats.dirs} directories, pass ${stats.passes}`);
      // Walked again when the tree learns that something changed on the computer: what changed lost its bytes here.
      const seen = tree.stats.changed;
      while (!stopped && tree.stats.changed === seen) await sleep(maintainMs);
    }
  })().catch((e) => {
    o.log?.(`projection hydrate: stopped (${(e as Error).message})`);
  });

  return {
    stop() {
      stopped = true;
      for (const w of wake.splice(0)) w();
    },
    stats: () => ({ ...stats }),
    done,
  };
}
