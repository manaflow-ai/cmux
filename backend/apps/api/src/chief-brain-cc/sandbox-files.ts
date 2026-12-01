import type { ChiefBrainDO } from "../chief-brain/brain-do.ts"
import { writeConfig } from "../chief-brain/brain-store.ts"
import { CcError } from "./vm.ts"
import { providerCall } from "../machine-providers.ts"

/**
 * Files and snapshots of the Chief's sandboxes. Called by sandbox.ts after its owner check; the provider calls run
 * on the platform with the team key (cmux-platform src/server/apiProviders/chiefVm/files.ts), and this file keeps
 * the checks and the answers. Reads work on a paused or stopped VM without
 * waking it; writes wake it. The turn machine's runner takes at most 200 kB a call, so file data moves in
 * base64 chunks of at most CHUNK bytes: `read` takes an offset and length, `write` writes a small file whole,
 * and `upload_*` is the provider's resumable upload (to 16 GiB) a chunk at a time.
 *
 * Snapshots: only the ones this Chief took (cb_config `cc_snapshots`) are reachable; each is kept SNAP_TTL_S by
 * default. `fork` is a snapshot of a running VM (under 1 ms of pause) and a new sandbox from it.
 */
export const CHUNK = 128 * 1024
const SNAP_TTL_S = 7 * 86_400
type Out = { status: number; json: unknown }
type Req = Record<string, unknown>
export type Snap = { id: string; name: string | null; source: string; created_at: number }

const pathOf = (req: Req): string | null => (typeof req.path === "string" && req.path.startsWith("/") && req.path.length <= 4096 && !req.path.includes("\0") ? req.path : null)
const BAD_PATH: Out = { status: 400, json: { error: "path must be absolute" } }
/** The platform's answer to one provider call: status, JSON body, message, and a read's bytes and Content-Range. */
type Reply = { status: number; json: unknown; message: string | null; data?: string; range?: string | null }
const ok = (r: Reply) => r.status >= 200 && r.status < 300
const op = async (b: ChiefBrainDO, method: string, ...args: Array<unknown>): Promise<Reply> => {
  try {
    return (await providerCall(b.doEnv, { kind: "chiefVm", method: method as never, args })) as Reply
  } catch (e) {
    throw new CcError(e instanceof Error ? e.message : `${method}: failed`)
  }
}
const fail = (what: string, r: Reply): Out => ({ status: r.status === 404 ? 404 : r.status === 400 || r.status === 409 || r.status === 429 ? r.status : 502, json: { error: `${what} (${r.status})${r.message ? `: ${r.message}` : ""}` } })
const b64 = (bytes: Uint8Array) => {
  let s = ""
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(s)
}
const unb64 = (s: string): Uint8Array | null => {
  try {
    return Uint8Array.from(atob(s), (c) => c.charCodeAt(0))
  } catch {
    return null
  }
}

/** The fs verbs: read, write, ls, mkdir, stat, rm, exists, upload_begin, upload_chunk, upload_status, upload_commit, upload_abort. */
export const fileVerb = async (b: ChiefBrainDO, vm: string, verb: string, req: Req): Promise<Out> => {
  if (verb.startsWith("upload_") && verb !== "upload_begin") {
    const up = typeof req.upload_id === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(req.upload_id) ? req.upload_id : null
    if (!up) return { status: 400, json: { error: "upload_id is missing" } }
    if (verb === "upload_chunk") {
      const off = Number(req.offset)
      const bytes = typeof req.data === "string" ? unb64(req.data) : null
      if (!Number.isInteger(off) || off < 0 || !bytes || bytes.length === 0 || bytes.length > CHUNK) return { status: 400, json: { error: `a chunk is base64 data of 1 to ${CHUNK} bytes at a whole offset` } }
      const r = await op(b, "fs.uploadChunk", vm, up, off, b64(bytes))
      return ok(r) ? { status: 200, json: { upload: r.json } } : fail("chunk not taken", r)
    }
    const r = await op(b, "fs.upload", vm, up, verb === "upload_status" ? "status" : verb === "upload_commit" ? "commit" : "abort")
    if (!ok(r)) return fail(`${verb.slice(7)} failed`, r)
    return { status: 200, json: verb === "upload_status" ? { upload: r.json } : { ok: true } }
  }
  const path = pathOf(req)
  if (!path) return BAD_PATH
  switch (verb) {
    case "read": {
      const offset = Math.max(0, Number(req.offset) || 0)
      const length = Math.min(CHUNK, Math.max(1, Number(req.length) || CHUNK))
      const r = await op(b, "fs.read", vm, path, offset, length)
      if (r.status === 416) return { status: 200, json: { data: "", bytes: 0, offset, eof: true } }
      if (!ok(r)) return fail("not read", r)
      const bytes = unb64(r.data ?? "") ?? new Uint8Array()
      const total = Number(/\/(\d+)$/.exec(r.range ?? "")?.[1] ?? NaN)
      const all = bytes.length > length ? bytes.subarray(offset, offset + length) : bytes
      const size = Number.isFinite(total) ? total : r.status === 200 ? bytes.length : null
      return { status: 200, json: { data: b64(all), bytes: all.length, offset, size, eof: size !== null ? offset + all.length >= size : all.length < length } }
    }
    case "write": {
      const bytes = typeof req.data === "string" ? unb64(req.data) : null
      if (!bytes || bytes.length > CHUNK) return { status: 400, json: { error: `write takes base64 data of at most ${CHUNK} bytes (larger files: upload_begin)` } }
      const mode = req.mode === undefined ? undefined : Number(req.mode)
      if (mode !== undefined && (!Number.isInteger(mode) || mode < 0 || mode > 0o7777)) return { status: 400, json: { error: "mode must be octal permission bits" } }
      const r = await op(b, "fs.write", vm, path, b64(bytes), mode ?? null)
      if (!ok(r)) return fail("not written", r)
      return { status: 200, json: { path, bytes: bytes.length } }
    }
    case "upload_begin": {
      const size = Number(req.size)
      if (!Number.isInteger(size) || size < 0 || size > 16 * 1024 ** 3) return { status: 400, json: { error: "size must be the file's byte count (at most 16 GiB)" } }
      const sha = typeof req.sha256 === "string" && /^[0-9a-f]{64}$/.test(req.sha256) ? req.sha256 : undefined
      const r = await op(b, "fs.uploadBegin", vm, { path, size, ...(sha ? { sha256: sha } : {}), ...(req.mode !== undefined ? { mode: Number(req.mode) } : {}) })
      return ok(r) ? { status: 200, json: { upload: r.json, chunk: CHUNK } } : fail("upload not started", r)
    }
    case "ls":
    case "stat":
    case "exists": {
      const r = await op(b, "fs.look", vm, verb === "ls" ? "dir" : verb, path)
      return ok(r) ? { status: 200, json: r.json } : fail(`${verb} failed`, r)
    }
    case "mkdir":
    case "rm": {
      const r = await op(b, "fs.change", vm, verb, path)
      if (!ok(r)) return fail(`${verb} failed`, r)
      return { status: 200, json: { ok: true, path } }
    }
  }
  return { status: 400, json: { error: "fs verb must be read, write, ls, mkdir, stat, rm, exists or upload_begin|chunk|status|commit|abort" } }
}

export const snapsOf = (b: ChiefBrainDO): Array<Snap> => {
  const raw = b.sql.exec<{ value: string }>(`SELECT value FROM cb_config WHERE name = 'cc_snapshots'`).toArray()[0]?.value
  try {
    const xs = JSON.parse(raw ?? "[]") as Array<Snap>
    return Array.isArray(xs) ? xs.filter((x) => typeof x?.id === "string") : []
  } catch {
    return []
  }
}
const saveSnaps = (b: ChiefBrainDO, xs: ReadonlyArray<Snap>) => writeConfig(b.sql, { cc_snapshots: JSON.stringify(xs) })
const snapView = (s: Snap, r: Record<string, unknown> | null) => ({ ...s, state: r ? "ready" : "unknown", display_name: typeof r?.displayName === "string" ? r.displayName : s.name, ttl_seconds: typeof r?.ttlSeconds === "number" ? r.ttlSeconds : null, size_bytes: typeof r?.sizeBytes === "number" ? r.sizeBytes : null })

/** Snapshots VM `vm` (memory and disk) and keeps the id as this Chief's. */
export const takeSnapshot = async (b: ChiefBrainDO, vm: string, req: Req): Promise<Out & { snap?: Snap }> => {
  const name = typeof req.name === "string" && req.name.length <= 200 ? req.name : null
  const ttl = req.ttl_seconds === undefined ? SNAP_TTL_S : Number(req.ttl_seconds)
  if (!Number.isInteger(ttl) || ttl < 60 || ttl > 90 * 86_400) return { status: 400, json: { error: "ttl_seconds must be a whole number from 60 to 7776000" } }
  const r = await op(b, "snapshot.take", vm, ttl, name)
  if (!ok(r)) return fail("no snapshot", r)
  const body = r.json as { snapshotId?: unknown } | null
  if (typeof body?.snapshotId !== "string") return { status: 502, json: { error: "the provider did not name the snapshot" } }
  const snap: Snap = { id: body.snapshotId, name, source: vm, created_at: Date.now() }
  saveSnaps(b, [...snapsOf(b), snap])
  return { status: 200, json: { snapshot: { ...snap, ttl_seconds: ttl } }, snap }
}

/** snapshots, snapshot_get, snapshot_rename, snapshot_delete on this Chief's own snapshots. */
export const snapshotVerb = async (b: ChiefBrainDO, verb: string, req: Req): Promise<Out> => {
  if (verb === "snapshots") {
    const out: Array<ReturnType<typeof snapView>> = []
    const kept: Array<Snap> = []
    for (const s of snapsOf(b)) {
      const r = await op(b, "snapshot.get", s.id).catch(() => null)
      if (r?.status === 404) continue
      kept.push(s)
      out.push(snapView(s, r && ok(r) ? (r.json as Record<string, unknown> | null) : null))
    }
    saveSnaps(b, kept)
    return { status: 200, json: { snapshots: out } }
  }
  const s = snapsOf(b).find((x) => x.id === req.snapshot)
  if (!s) return { status: 404, json: { error: "not one of your snapshots (chief-vm snapshots)" } }
  if (verb === "snapshot_get") {
    const r = await op(b, "snapshot.get", s.id)
    if (!r) throw new CcError("snapshot read: no answer")
    return ok(r) ? { status: 200, json: { snapshot: snapView(s, r.json as Record<string, unknown> | null) } } : fail("not found", r)
  }
  if (verb === "snapshot_rename") {
    if (typeof req.name !== "string" || !req.name || req.name.length > 200) return { status: 400, json: { error: "name must be text (at most 200 characters)" } }
    const r = await op(b, "snapshot.rename", s.id, req.name)
    if (!ok(r)) return fail("not renamed", r)
    saveSnaps(b, snapsOf(b).map((x) => (x.id === s.id ? { ...x, name: req.name as string } : x)))
    return { status: 200, json: { snapshot: { ...s, name: req.name } } }
  }
  if (verb === "snapshot_delete") {
    const r = await op(b, "snapshot.remove", s.id)
    if (!ok(r) && r.status !== 404) return fail("not deleted", r)
    saveSnaps(b, snapsOf(b).filter((x) => x.id !== s.id))
    return { status: 200, json: { deleted: s.id } }
  }
  return { status: 400, json: { error: "snapshot verb must be snapshots, snapshot_get, snapshot_rename or snapshot_delete" } }
}
