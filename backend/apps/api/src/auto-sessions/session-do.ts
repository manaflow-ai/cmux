import { envForObject } from "../build-space.ts"
import { DurableObject } from "cloudflare:workers"
import { personalTeamIdFor } from "../domains/user.ts"
import type { Env, RawEnv } from "../env.ts"
import { appendEvents, dropEvents, EVENTS_TABLE, planAppend, readEvents, type EventIn, type EventOut } from "./events.ts"
import { ackInbox, addMessage, dropInbox, INBOX_TABLE, readInbox, sentState, type InboxMessage } from "./inbox.ts"
import { ackAssignment, ackedInbox, close, cloudRecord, deliver, edit, fence, keep, leaseDue, machineSet, nextDue, openRecord, release, renew, tick, type LeaseRole, type OpenInput, type Refuse, type RenewInput, type Step } from "./lease.ts"
import { machineGone } from "./machine-gone.ts"
import { isVm, LEASE_MS, MAX_CHAT_BYTES, MAX_CHUNK_BYTES, MAX_INBOX_PENDING, MAX_WAIT_MS, viewOf, vmHolder, type AutoCaller, type AutoIndexEntry, type AutoMachine, type AutoRecord, type AutoRefusal, type AutoRepo, type AutoResult, type AutoSessionView, type InboxState, type MoveTo } from "./model.ts"
import { claimDevice } from "./devices.ts"
import { give, move } from "./move.ts"
import {
  armIndexRetry,
  indexState,
  insertRecord,
  loadRecord,
  markIndexed,
  saveRecord,
  openRecordTable,
} from "./record-store.ts";
import { acceptSnapshot, chunkNames, CHUNKS_TABLE, dropSnapshots, getChunk, hasChunk, putChunk, readSnapshot, roomForChunk, sha256Hex, SNAPSHOTS_TABLE, weighChunks } from "./snapshots.ts"

/** How soon a chat retries a failed write to its owner's index. */
const INDEX_RETRY_MS = 30_000
/** How soon the alarm looks again after it could not read the owner's Auto machine. */
const ALARM_RETRY_MS = 5_000
const COPY_TABLES = [EVENTS_TABLE, CHUNKS_TABLE, SNAPSHOTS_TABLE, INBOX_TABLE]

const ok = <T>(value: T): AutoResult<T> => ({ ok: true, value })
const NOT_FOUND: AutoRefusal = { ok: false, code: "not_found", message: "Auto chat not found" }
const MACHINES_UNREAD: AutoRefusal = { ok: false, code: "auto.machines_unread", message: "the Cloud could not read the owner's Cloud machines; try again" }
const TOO_LARGE: Refuse = { fail: "auto.too_large", message: "the chat is too large to keep a Cloud copy" }

const indexEntry = (r: AutoRecord, now: number): AutoIndexEntry => ({
  id: r.id,
  owner: r.owner,
  view: viewOf(r, now),
  assignment: r.assignment !== null && isVm(r.holder) && r.machine !== null && r.team !== null ? { kind: r.assignment, machine: r.machine, team: r.team } : null,
  wake: r.move?.machine ?? null
})

/**
 * AutoSessionDO: one per Auto chat (name = `<owner>/<chat id>`, so no caller reaches another owner's chat). It is
 * the only writer of the chat's record, lease, events, chunks, snapshot and inbox.
 *
 * Every change is one decision and its write in one storage transaction (`apply`): a pure rule of lease.ts reads
 * the record there and answers the next one or a refusal. After a change a viewer can see, it wakes its waits and
 * writes its row in the owner's AutoSessionIndexDO. That row also carries the assignment a machine has not acked,
 * which is how the machine finds its chats and how the index knows to start it, and the machine a move waits on.
 *
 * One alarm serves four clocks: a laptop's lease end, a standby that stopped renewing, a wish to move the chat
 * that its holder did not act on, and the retry of an index write that did not land. The change that moves a
 * clock sets the alarm in the same write.
 */
export class AutoSessionDO extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, raw: RawEnv) {
    super(ctx, envForObject(ctx, raw))
    openRecordTable(ctx.storage.sql)
  }

  private readonly waiters = new Set<() => void>()
  /** Alarm runs in order, one at a time; a test waits on it. */
  alarmIdle: Promise<void> = Promise.resolve()

  private get sql(): SqlStorage {
    return this.ctx.storage.sql
  }

  /**
   * The chat, when `by` may reach it. An owner reaches their own chats. A machine reaches a chat it holds; for a
   * write, also one it held last, so it is told `auto.stale_epoch` rather than that the chat is gone.
   */
  private admitted(by: AutoCaller, write: boolean): AutoRecord | undefined {
    const r = loadRecord(this.sql)
    if (!r || r.owner !== by.owner) return undefined
    if (by.kind === "owner" || r.holder === vmHolder(by.machine)) return r
    return write && r.machine === by.machine ? r : undefined
  }

  /**
   * The owner's Auto machine for a chat of `of.team`: the one they named, else one of their own Cloud machines in
   * that team, which the owner's index picks and keeps for that team's chats (index-do.ts `autoMachine`, the one
   * lookup every reader of the Auto machine calls). A pick is never one made for another team's chat.
   */
  private autoMachine(of: { readonly owner: string; readonly team: string | null }): Promise<AutoMachine | null> {
    const ns = this.env.AUTO_SESSION_INDEX_DO!
    return ns.get(ns.idFromName(of.owner)).autoMachine(of.owner, of.team)
  }

  /** Whether the owner's index could not read their machines for a chat of `of.team` the last time it looked. */
  private machineUnread(of: { readonly owner: string; readonly team: string | null }): Promise<boolean> {
    const ns = this.env.AUTO_SESSION_INDEX_DO!
    return ns.get(ns.idFromName(of.owner)).machineUnread(of.owner, of.team).catch(() => false)
  }

  /**
   * A chat that waits for a machine asks for one again when its owner reads it, so a machine made since is found
   * with no further step. Not at a renewal: those come every 10 s. A look that cannot run leaves the chat waiting.
   */
  private async sought(r: AutoRecord): Promise<AutoRecord> {
    if (r.blocked !== "no_machine") return r
    const machine = await this.autoMachine(r).catch(() => null)
    if (machine) await this.machineSet(r.owner, machine)
    return loadRecord(this.sql) ?? r
  }

  /** Sets the alarm to the nearest clock, or clears it. Call it before any await after a write, so the alarm commits with the write. */
  private async schedule(notBefore = 0): Promise<void> {
    const r = loadRecord(this.sql)
    if (!r) return
    const { indexed, retryAt } = indexState(this.sql)
    const times = [nextDue(r), indexed < r.version && retryAt > 0 ? retryAt : null].filter((t): t is number => t !== null)
    if (times.length === 0) return this.ctx.storage.deleteAlarm()
    await this.ctx.storage.setAlarm(Math.max(Math.min(...times), notBefore))
  }

  /** After a change a viewer can see: wake the waits, write the owner's index. The change armed the retry, so a write lost here is tried again. */
  private async changed(): Promise<void> {
    for (const wake of [...this.waiters]) wake()
    const r = loadRecord(this.sql)!
    if (indexState(this.sql).indexed >= r.version) return
    let set: AutoMachine | null = null
    try {
      const ns = this.env.AUTO_SESSION_INDEX_DO!
      set = await ns.get(ns.idFromName(r.owner)).put(indexEntry(r, Date.now()))
      markIndexed(this.sql, r.version)
    } catch (e) {
      console.warn(JSON.stringify({ msg: "auto_sessions.index_put_failed", error: String(e).slice(0, 200) }))
      armIndexRetry(this.sql, Date.now() + INDEX_RETRY_MS)
    }
    await this.schedule()
    // To a chat that waits for an Auto machine, or sits unpicked on one that is not the Auto machine any more, the
    // index answers the one stored for it. So a machine set while this chat was being parked or moved, or whose
    // word did not reach this chat, is not missed.
    if (set) await this.machineSet(r.owner, set)
  }

  /**
   * One decision and its write, in one transaction: `decide` reads the record there and answers the record to
   * write, an answer with no write, or a refusal. A write a viewer can see (`loud`) takes the next version and arms
   * the index retry in the same transaction; a quiet one (a renewal that changes nothing a viewer sees, a chunk)
   * moves no version, so no wait wakes for it.
   */
  private async apply<T>(decide: (r: AutoRecord, now: number) => Step<T>): Promise<AutoResult<{ readonly out: T; readonly session: AutoSessionView }>> {
    const now = Date.now()
    const done = this.ctx.storage.transactionSync((): { readonly refused: AutoRefusal } | { readonly out: T; readonly rec: AutoRecord; readonly wrote: boolean; readonly loud: boolean } => {
      const r = loadRecord(this.sql)!
      const step = decide(r, now)
      if ("fail" in step) return { refused: { ok: false, code: step.fail, message: step.message, session: viewOf(r, now), ...(step.extra ? { extra: step.extra } : {}) } }
      if (!step.rec) return { out: step.out, rec: r, wrote: false, loud: false }
      const loud = step.loud === true
      const rec: AutoRecord = loud ? { ...step.rec, version: r.version + 1, updatedAt: now } : step.rec
      saveRecord(this.sql, rec)
      if (loud) armIndexRetry(this.sql, now + INDEX_RETRY_MS)
      return { out: step.out, rec, wrote: true, loud }
    })
    if ("refused" in done) return done.refused
    if (done.wrote) await this.schedule()
    if (done.loud) await this.changed()
    return ok({ out: done.out, session: viewOf(done.rec, now) })
  }

  override alarm(): Promise<void> {
    // A run that threw must not end the queue: the next alarm still runs.
    return (this.alarmIdle = this.alarmIdle.catch(() => undefined).then(() => this.due()))
  }

  /**
   * The alarm: a laptop's lease that ran out, standbys that lapsed, a wish to move the chat that ran out, an index
   * write to try again. A failure of the
   * work looks again shortly. Only a failure to set the next alarm is thrown, so the runtime runs this alarm again:
   * swallowed, it would leave a lease that never runs out.
   */
  private async due(): Promise<void> {
    let notBefore = 0
    try {
      const r = loadRecord(this.sql)
      if (!r) return
      const now = Date.now()
      if ((nextDue(r) ?? Infinity) <= now) {
        // The Auto machine is read only for a lease that ran out (an unheard machine's chat goes to a laptop, never to it); nothing else changed if that read was not needed.
        const machine = leaseDue(r, now) ? await this.autoMachine(r) : null
        await this.apply<null>((current) => {
          const next = tick(current, machine, now)
          return next ? { out: null, rec: next, loud: true } : { out: null }
        })
      }
      const { indexed, retryAt } = indexState(this.sql)
      if (indexed < loadRecord(this.sql)!.version && retryAt <= Date.now()) await this.changed()
    } catch (e) {
      console.warn(JSON.stringify({ msg: "auto_sessions.alarm_failed", error: String(e).slice(0, 200) }))
      notBefore = Date.now() + ALARM_RETRY_MS
    }
    await this.schedule(notBefore)
  }

  private async create(rec: AutoRecord, also: () => void): Promise<AutoResult<AutoSessionView>> {
    this.ctx.storage.transactionSync(() => {
      insertRecord(this.sql, rec, COPY_TABLES)
      also()
      armIndexRetry(this.sql, rec.createdAt + INDEX_RETRY_MS)
    })
    await this.schedule()
    await this.changed()
    return ok(viewOf(loadRecord(this.sql)!, Date.now()))
  }

  /**
   * `PUT /v1/auto-sessions/:id`. With `input`: the first call makes the chat, held by the laptop that sent it, at
   * epoch 1; later calls update what it names, and open a closed chat again. Without (`auto: false`): the chat closes.
   */
  async open(by: AutoCaller, id: string, team: string | null, input: OpenInput | null): Promise<AutoResult<AutoSessionView>> {
    const owner = by.owner
    const existing = loadRecord(this.sql)
    if (existing && existing.owner !== owner) return NOT_FOUND
    // The laptop that opens or updates the chat names itself as its holder: it must be that device's install.
    const wrong = input ? claimDevice(this.sql, by, `device:${input.device}`) : null
    if (wrong) return wrong
    if (!existing) return input ? this.create(openRecord(id, owner, team, input, Date.now()), () => undefined) : NOT_FOUND
    const r = await this.apply<null>((current, now) => {
      if (input) return edit(current, input, now)
      const step = close(current)
      if (!("fail" in step) && step.rec) {
        dropEvents(this.sql)
        dropSnapshots(this.sql)
        dropInbox(this.sql)
      }
      return step
    })
    return r.ok ? ok(r.value.session) : r
  }

  /**
   * `POST /v1/auto-sessions`: a chat started with no laptop. The Auto machine holds it and has to create it; its
   * first message waits in the inbox. `team`: the caller's, where a machine is looked for when the owner named none.
   * `input.keepInCloud`: the chat is made in Cloud mode.
   */
  async createCloud(owner: string, id: string, team: string | null, input: { readonly title: string; readonly harness: string; readonly repo: AutoRepo; readonly keepInCloud?: boolean; readonly message: { readonly id: string; readonly text: string } }): Promise<AutoResult<AutoSessionView>> {
    const seen = loadRecord(this.sql)
    if (seen) return seen.owner === owner ? ok(viewOf(seen, Date.now())) : NOT_FOUND
    const machine = await this.autoMachine({ owner, team })
    if (!machine) return { ok: false, code: "auto.no_machine", message: "the owner has no Cloud machine for Auto chats" }
    // A repeat of the same request may have made it while the machine was read.
    const again = loadRecord(this.sql)
    if (again) return ok(viewOf(again, Date.now()))
    const now = Date.now()
    return this.create(cloudRecord(id, owner, machine, input, now), () => addMessage(this.sql, 1, input.message.id, input.message.text, "resuming", now))
  }

  async get(by: AutoCaller): Promise<AutoResult<AutoSessionView>> {
    const r = this.admitted(by, false)
    if (!r) return NOT_FOUND
    return ok(viewOf(by.kind === "owner" ? await this.sought(r) : r, Date.now()))
  }

  /** The chat once its version is past `after`, once it is closed, or at the deadline (at most MAX_WAIT_MS). No timer outlives its request. */
  async wait(owner: string, after: number, waitMs: number): Promise<AutoResult<AutoSessionView>> {
    const deadline = Date.now() + Math.max(0, Math.min(waitMs, MAX_WAIT_MS))
    const first = this.admitted({ kind: "owner", owner }, false)
    if (first) await this.sought(first)
    for (;;) {
      const r = this.admitted({ kind: "owner", owner }, false)
      if (!r) return NOT_FOUND
      if (r.version > after || !r.auto || Date.now() >= deadline) return ok(viewOf(r, Date.now()))
      await new Promise<void>((resolve) => {
        const done = () => (clearTimeout(timer), this.waiters.delete(done), resolve())
        const timer = setTimeout(done, Math.max(0, deadline - Date.now()))
        this.waiters.add(done)
      })
    }
  }

  async lease(by: AutoCaller, input: RenewInput): Promise<AutoResult<{ readonly session: AutoSessionView; readonly role: LeaseRole; readonly leaseMs: number; readonly move?: MoveTo; readonly moveAt?: number }>> {
    if (!this.admitted(by, true)) return NOT_FOUND
    const wrong = claimDevice(this.sql, by, input.holder)
    if (wrong) return wrong
    const r = await this.apply((current, now) => renew(current, by, input, now))
    if (!r.ok) return r
    const { session, out } = r.value
    // The holder learns here that the person asked to move the chat: it stops, stores its copy and gives. `moveAt`
    // is when they asked: asking again starts the wish's time again (move.ts), so a holder that a give was refused
    // tells a new ask from the one it already answered.
    return ok({ session, role: out.role, leaseMs: LEASE_MS, ...(out.role === "holder" && session.move ? { move: session.move.to, moveAt: session.move.at } : {}) })
  }

  async release(by: AutoCaller, holder: string, epoch: number): Promise<AutoResult<AutoSessionView>> {
    const held = this.admitted(by, true)
    if (!held) return NOT_FOUND
    const wrong = claimDevice(this.sql, by, holder)
    if (wrong) return wrong
    const machine = await this.autoMachine(held)
    const r = await this.apply((current, now) => release(current, by, holder, epoch, machine, now))
    return r.ok ? ok(r.value.session) : r
  }

  async ackAssignment(by: AutoCaller, holder: string, epoch: number): Promise<AutoResult<AutoSessionView>> {
    if (!this.admitted(by, true)) return NOT_FOUND
    const r = await this.apply((current, now) => ackAssignment(current, by, holder, epoch, now))
    return r.ok ? ok(r.value.session) : r
  }

  /**
   * Who may move a chat or say whether it is kept in the Cloud (`keep`, `move`): its owner, and the Cloud machine that
   * holds it now, for the agent of a chat that runs there (Leo, 2026-11-25: "cli stuff/agents being able to toggle
   * to and from and whatever autocloud and such"). A machine the chat is only assigned to, or another machine, is not
   * admitted.
   */
  private mover(by: AutoCaller): AutoRecord | undefined {
    if (by.kind === "owner") return this.admitted(by, true)
    const r = this.admitted(by, true)
    return r && r.holder === vmHolder(by.machine) ? r : undefined
  }

  async keep(by: AutoCaller, keepInCloud: boolean): Promise<AutoResult<AutoSessionView>> {
    if (!this.mover(by)) return NOT_FOUND
    const r = await this.apply((current) => keep(current, keepInCloud))
    return r.ok ? ok(r.value.session) : r
  }

  /**
   * `POST move`: the person moves the chat now (move.ts). To the Cloud, the owner's Auto machine is found first,
   * by the lookup a takeover uses; the chat's row in the owner's index then names it, so it is started.
   */
  async move(by: AutoCaller, to: MoveTo, device: string | null): Promise<AutoResult<AutoSessionView>> {
    const chat = this.mover(by)
    if (!chat) return NOT_FOUND
    const machine = to === "cloud" && chat.auto ? await this.autoMachine(chat) : null
    // A look that could not read the owner's machines is not "no machine": say the Cloud did not answer.
    if (to === "cloud" && chat.auto && !machine && (await this.machineUnread(chat))) return MACHINES_UNREAD
    const r = await this.apply((current, now) => move(current, to, device, machine, now))
    return r.ok ? ok(r.value.session) : r
  }

  /** `POST give`: the holder hands the chat over as the person asked (move.ts). */
  async give(by: AutoCaller, holder: string, epoch: number): Promise<AutoResult<AutoSessionView>> {
    const held = this.admitted(by, true)
    if (!held) return NOT_FOUND
    const machine = await this.autoMachine(held)
    const r = await this.apply((current, now) => give(current, by, holder, epoch, machine, now))
    return r.ok ? ok(r.value.session) : r
  }

  /**
   * The owner has an Auto machine: a chat that was waiting for one, or was given to another that never picked it
   * up, goes to it. `picked`: the store picked `machine` for the chats of its team, so a chat of another team
   * stays where it is (a chat with no team is in its owner's personal one). A machine the owner named takes any.
   */
  async machineSet(owner: string, machine: AutoMachine, picked = false): Promise<void> {
    if (!this.admitted({ kind: "owner", owner }, true)) return
    await this.apply<null>((current, now) => {
      if (picked && (current.team ?? personalTeamIdFor(owner)) !== machine.team) return { out: null }
      const next = machineSet(current, machine, now)
      return next ? { out: null, rec: next, loud: true } : { out: null }
    })
  }

  /** The machine the store picked is gone, with no other in its place: a chat it never picked up waits for a machine again (machine-gone.ts). */
  async machineGone(owner: string, machine: string): Promise<void> {
    if (!this.admitted({ kind: "owner", owner }, true)) return
    await this.apply<null>((current) => {
      const next = machineGone(current, machine)
      return next ? { out: null, rec: next, loud: true } : { out: null }
    })
  }

  /** `POST events`: new events go on from the last stored one. A repeat of stored seqs changes nothing; a hole is refused with the last seq stored. */
  async appendEvents(by: AutoCaller, holder: string, epoch: number, events: ReadonlyArray<EventIn>): Promise<AutoResult<{ readonly lastSeq: number }>> {
    if (!this.admitted(by, true)) return NOT_FOUND
    const wrong = claimDevice(this.sql, by, holder)
    if (wrong) return wrong
    const r = await this.apply<number>((current) => {
      const refused = fence(current, by, holder, epoch)
      if (refused) return refused
      const plan = planAppend(current.lastSeq, events)
      if ("gap" in plan) return { fail: "auto.seq_gap", message: `event ${plan.gap} does not follow ${current.lastSeq}`, extra: { lastSeq: current.lastSeq } }
      const last = plan.fresh.at(-1)
      if (!last) return { out: current.lastSeq }
      const bytes = plan.fresh.reduce((sum, e) => sum + e.record.length, 0)
      if (current.eventBytes + bytes > MAX_CHAT_BYTES) return TOO_LARGE
      appendEvents(this.sql, plan.fresh)
      return { out: last.seq, loud: true, rec: { ...current, lastSeq: last.seq, eventBytes: current.eventBytes + bytes } }
    })
    return r.ok ? ok({ lastSeq: r.value.out }) : r
  }

  async events(by: AutoCaller, after: number, limit: number): Promise<AutoResult<{ readonly events: ReadonlyArray<EventOut>; readonly lastSeq: number }>> {
    const r = this.admitted(by, false)
    return r ? ok({ events: readEvents(this.sql, after, limit), lastSeq: r.lastSeq }) : NOT_FOUND
  }

  /** `PUT chunks/:sha256`: the bytes are kept only under the name that is their SHA-256. A chunk already stored is accepted again as it is. */
  async putChunk(by: AutoCaller, holder: string, epoch: number, sha: string, bytes: ArrayBuffer): Promise<AutoResult<null>> {
    if (!this.admitted(by, true)) return NOT_FOUND
    const wrong = claimDevice(this.sql, by, holder)
    if (wrong) return wrong
    const oversize = bytes.byteLength > MAX_CHUNK_BYTES
    const named = oversize || (await sha256Hex(bytes)) === sha
    const r = await this.apply<null>((current, now) => {
      const refused = fence(current, by, holder, epoch)
      if (refused) return refused
      if (oversize) return { fail: "auto.too_large", message: `a chunk is at most ${MAX_CHUNK_BYTES} bytes` }
      if (!named) return { fail: "auto.chunk_mismatch", message: "the bytes do not hash to the chunk's name" }
      if (hasChunk(this.sql, sha)) return { out: null }
      if (!roomForChunk(this.sql, bytes.byteLength, now)) return TOO_LARGE
      putChunk(this.sql, sha, bytes, now)
      return { out: null }
    })
    return r.ok ? ok(null) : r
  }

  async chunk(by: AutoCaller, sha: string): Promise<AutoResult<ArrayBuffer>> {
    if (!this.admitted(by, false)) return NOT_FOUND
    const bytes = getChunk(this.sql, sha)
    return bytes ? ok(bytes) : { ok: false, code: "not_found", message: "chunk not found" }
  }

  /**
   * `POST snapshot`: the manifest (its JSON text, and the `lastSeq` it names) becomes the chat's snapshot only when
   * every chunk it names is stored; the one before it and the chunks it does not name are dropped. It counts as
   * covering the chat only through the events that are stored: a manifest that names a later `lastSeq` than the
   * chat's must not let a machine's hand-back skip events the machine stores after it. A laptop that was given the
   * chat shows with its first snapshot that it has the Cloud copy (`owesImport`).
   */
  async putSnapshot(by: AutoCaller, holder: string, epoch: number, manifest: string, lastSeq: number): Promise<AutoResult<{ readonly snapshot: number }>> {
    if (!this.admitted(by, true)) return NOT_FOUND
    const wrong = claimDevice(this.sql, by, holder)
    if (wrong) return wrong
    const names = chunkNames(JSON.parse(manifest))
    const r = await this.apply<number>((current, now) => {
      const refused = fence(current, by, holder, epoch)
      if (refused) return refused
      if (!names) return TOO_LARGE
      const { missing, bytes } = weighChunks(this.sql, names)
      if (missing.length > 0) return { fail: "auto.snapshot_incomplete", message: `${missing.length} of the manifest's chunks are not stored`, extra: { missing } }
      if (bytes > MAX_CHAT_BYTES) return TOO_LARGE
      const n = current.snapshot + 1
      acceptSnapshot(this.sql, n, manifest, names, now)
      return { out: n, loud: true, rec: { ...current, snapshot: n, snapshotSeq: Math.min(lastSeq, current.lastSeq), owesImport: false } }
    })
    return r.ok ? ok({ snapshot: r.value.out }) : r
  }

  async snapshot(by: AutoCaller): Promise<AutoResult<{ readonly snapshot: number; readonly manifest: string }>> {
    if (!this.admitted(by, false)) return NOT_FOUND
    const found = readSnapshot(this.sql)
    return found ? ok(found) : { ok: false, code: "auto.no_snapshot", message: "the chat has no snapshot" }
  }

  /** `POST inbox`: a message for the chat from any of the owner's devices. The same id again answers what the first answered. */
  async post(owner: string, message: { readonly id: string; readonly text: string }): Promise<AutoResult<{ readonly state: InboxState; readonly session: AutoSessionView }>> {
    const chat = this.admitted({ kind: "owner", owner }, true)
    if (!chat) return NOT_FOUND
    const machine = await this.autoMachine(chat)
    const r = await this.apply<InboxState>((current, now) => {
      if (!current.auto) return { fail: "auto.closed", message: "Auto is off for this chat" }
      const sent = sentState(this.sql, message.id)
      if (sent) return { out: sent }
      if (current.inbox - current.inboxAcked >= MAX_INBOX_PENDING) return { fail: "auto.too_large", message: "too many messages are waiting for this chat" }
      const { rec, state } = deliver({ ...current, inbox: current.inbox + 1 }, machine, now)
      addMessage(this.sql, rec.inbox, message.id, message.text, state, now)
      return { out: state, rec, loud: true }
    })
    return r.ok ? ok({ state: r.value.out, session: r.value.session }) : r
  }

  async inbox(by: AutoCaller, after: number): Promise<AutoResult<{ readonly messages: ReadonlyArray<InboxMessage> }>> {
    const r = this.admitted(by, false)
    return r ? ok({ messages: readInbox(this.sql, after, r.inboxAcked) }) : NOT_FOUND
  }

  async ackInbox(by: AutoCaller, holder: string, epoch: number, through: number): Promise<AutoResult<AutoSessionView>> {
    if (!this.admitted(by, true)) return NOT_FOUND
    const wrong = claimDevice(this.sql, by, holder)
    if (wrong) return wrong
    const r = await this.apply<null>((current, now) => {
      const refused = fence(current, by, holder, epoch)
      if (refused) return refused
      const next = ackedInbox(current, through, now)
      if (!next) return { out: null }
      ackInbox(this.sql, next.inboxAcked)
      return { out: null, loud: true, rec: next }
    })
    return r.ok ? ok(r.value.session) : r
  }
}
