import type { FolderManifest, FolderPutRequest, MachineFolderRestoreRequest, MachineFolderRestoreResponse } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_MAX_BYTES, FOLDER_NS } from "@cloud-ts/protocol/ext/folder";
import { perControl } from "./per-control.ts";
import type { Feature, FeatureCtx } from "./types.ts";

// A folder of the person's computer as a new thread's working folder (protocol/src/ext/folder.ts).
//
// The thread names the folder (`CreateThreadRequest.folder`) and is placed at once; the client
// streams the folder's chunks into the move feature's chunk store meanwhile and posts the
// manifest here. Before the harness starts (stage "folder") this waits for the manifest, has
// the machine fetch and unpack the chunks over HTTP (so a VM needs no shared disk), and starts
// the session in the folder the machine made. The chunks are dropped once the folder is there.
// Needs the move feature (its chunk store and its machine chunk routes).

const json = (v: unknown, status = 200) => Response.json(v, { status });
const fail = (status: number, code: string, message: string) => json({ error: message, code }, status);

type Arrival = { manifest: FolderManifest } | { error: string };
type Pending = {
  owner: string | null;
  at: number;
  arrived?: Arrival;
  wait?: (a: Arrival) => void;
};

export type FoldersOptions = {
  /** How long a start waits for the client to finish the upload. */
  waitMs?: number;
  /** How long the machine may take to fetch and unpack the folder. */
  restoreMs?: number;
};

export function foldersFeature(o: FoldersOptions = {}): Feature {
  let ctx!: FeatureCtx;
  const waitMs = o.waitMs ?? 10 * 60_000;
  const restoreMs = o.restoreMs ?? 10 * 60_000;
  const pending = new Map<string, Pending>();

  const entry = (id: string, owner: string | null): Pending => {
    let p = pending.get(id);
    if (!p) {
      // Folders whose start never came (or never finished) are forgotten after the wait.
      for (const [k, x] of pending) if (!x.wait && Date.now() - x.at > waitMs) pending.delete(k);
      pending.set(id, (p = { owner, at: Date.now() }));
    }
    return p;
  };

  const shas = (m: FolderManifest) => m.payload.chunks;
  const hasBlob = (sha: string) => !!ctx.sql.get<{ sha: string }>("SELECT sha FROM move_blobs WHERE sha = ?", sha);

  function check(m: FolderManifest | undefined): string | null {
    if (!m || m.v !== 1 || (m.kind !== "git" && m.kind !== "files") || !m.payload || !Array.isArray(m.payload.chunks)) return "bad folder manifest";
    if (typeof m.name !== "string" || !m.name || m.name.includes("/") || m.name === "." || m.name === "..") return "bad folder name";
    if (m.kind === "git" && !m.git) return "a git folder without its commits";
    if (m.payload.size > FOLDER_MAX_BYTES) return "the folder is larger than a start may bring";
    const lost = shas(m).find((s) => !hasBlob(s));
    return lost ? `chunk ${lost.slice(0, 12)} of the folder was not uploaded` : null;
  }

  /** Drop a folder's chunks, unless a move's stored copy or another folder still waiting holds them. */
  function release(m: FolderManifest) {
    const held = new Set<string>();
    for (const p of pending.values()) if (p.arrived && "manifest" in p.arrived) for (const s of shas(p.arrived.manifest)) held.add(s);
    for (const sha of new Set(shas(m))) {
      if (held.has(sha)) continue;
      ctx.sql.run("DELETE FROM move_blobs WHERE sha = ? AND sha NOT IN (SELECT sha FROM move_transfer_blobs)", sha);
    }
  }

  function arrive(id: string, a: Arrival) {
    const p = pending.get(id)!;
    p.arrived = a;
    p.wait?.(a);
  }

  return {
    name: "folders",
    // Bun only, as the move feature whose chunk store it uses.
    runtimes: ["bun"],
    init(c) {
      ctx = c;
    },
    routes: () => ({
      "POST /v1/folders/:id": async (req, rc) => {
        const id = req.params.id!;
        if (!/^[A-Za-z0-9_-]{8,80}$/.test(id)) return fail(400, "bad_request", "bad folder id");
        const owner = rc.principal?.userId ?? null;
        const p = entry(id, owner);
        if (p.owner !== owner) return fail(404, "not_found", "no such folder");
        if (p.arrived) return fail(409, "arrived", "this folder already came");
        const b = (await req.json().catch(() => ({}))) as FolderPutRequest;
        if ("error" in b && typeof b.error === "string") {
          arrive(id, { error: b.error.slice(0, 2000) });
          return json({ ok: true });
        }
        const m = (b as { manifest?: FolderManifest }).manifest;
        const bad = check(m);
        if (bad) {
          arrive(id, { error: bad });
          return fail(400, "bad_manifest", bad);
        }
        arrive(id, { manifest: m! });
        return json({ ok: true });
      },
    }),
    async beforeSessionStart({ thread, machine, req }) {
      const f = req.folder;
      if (!f || typeof f.id !== "string") return;
      ctx.control.append(thread.id, { t: "status", status: "starting", detail: "folder" });
      const p = entry(f.id, thread.createdBy ?? null);
      if (p.owner !== (thread.createdBy ?? null)) throw new Error("the folder belongs to someone else");
      try {
        const a =
          p.arrived ??
          (await new Promise<Arrival>((resolve) => {
            const t = setTimeout(() => resolve({ error: "the folder did not arrive in time" }), waitMs);
            p.wait = (x) => {
              clearTimeout(t);
              resolve(x);
            };
          }));
        if ("error" in a) throw new Error(`The folder ${f.name} could not be brought to the machine: ${a.error}`);
        const body: MachineFolderRestoreRequest = { sessionId: thread.sessionId, manifest: a.manifest };
        const r = await ctx.requestMachine<MachineFolderRestoreResponse>(machine.id, FOLDER_NS, "restore", body, restoreMs);
        pending.delete(f.id);
        release(a.manifest);
        return { cwd: r.cwd };
      } finally {
        pending.delete(f.id);
      }
    },
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const folders = perControl(() => foldersFeature());
