// The `cmux` global: every catalog op as `cmux.<family>.<verb>(params, options)`,
// plus events, live queries, storage, egress, timers and the app's own info.
// Everything goes through the host's `__cmuxAppNative` ABI; the host checks
// scopes and grants (the VM is untrusted), this layer only shapes the calls.

import { batch, onAfterFlush, onCleanup, signal, type Read, type Write } from "./reactive.ts"

export interface Native {
  call(name: string, paramsJSON: string, optionsJSON: string, cbId: number): void
  subscribe(stream: string, filterJSON: string): number
  /** Opens a stream op as a sub: `cbId` resolves with the open's answer, items and the end arrive at `__cmuxAppEvent` (ABI.md, Streams). */
  openStream?(name: string, paramsJSON: string, optionsJSON: string, cbId: number): number
  unsubscribe(subId: number): void
  scene(mountId: string, opsJSON: string): void
  timer(ms: number, repeat: boolean): number
  clearTimer(timerId: number): void
  log(level: string, message: string): void
  commandDone(cbId: number, ok: boolean, resultJSON: string): void
  /** A batch of palette items for request `reqId` (ABI.md, palette). */
  paletteBatch?(reqId: number, generation: number, itemsJSON: string, isFinal: boolean, replace: boolean): void
  /** The end of palette request `reqId`: ok `{count}` or the detail, error `{code, message, details?}`. */
  paletteDone?(reqId: number, ok: boolean, json: string): void
  /** An IANA zone's offset at `atMs`: `{offsetMinutes, abbreviation}` or `{error}` (ABI.md). Hosts with Intl may omit it. */
  zone?(name: string, atMs: number): string
  /** Joins the daemon's signals cache entry of (name, params) for `mountId` ("" outside a mount); states arrive at `__cmuxAppWatch` (ABI.md, Signals). */
  watch?(name: string, paramsJSON: string, mountId: string, everySeconds: number): number
  /** Leaves a watch, or with `refresh` asks its entry for a read now. */
  unwatch?(watchId: number, refresh: boolean): void
  /** Every `cmux.state` value as one JSON object; the host keeps the last one across a reload (ABI.md, Kept state). */
  keepState?(valuesJSON: string): void
}

export class CmuxError extends Error {
  constructor(
    readonly code: string,
    message: string,
    readonly details?: unknown,
    readonly retryable = false
  ) {
    super(message)
    this.name = "CmuxError"
  }
}

/** The cancellation signal the runtime hands to palette sources (engines may lack AbortController). */
export interface AbortSignalLike {
  readonly aborted: boolean
  readonly reason: unknown
  addEventListener(type: "abort", fn: () => void): void
  removeEventListener(type: "abort", fn: () => void): void
}

export interface CallOptions {
  idempotencyKey?: string
  expectedRevision?: string
  /** A user-gesture token from cmux.gesture(); lets the owner accept a focus-changing op once. */
  gesture?: string
  /** Rejects the call with `aborted` when the signal fires; never sent to the host. */
  signal?: AbortSignalLike
}

/** Ops the host always provides, whatever the catalog lists. */
export const HOST_OPS = new Set(["action.run", "action.list", "app.storage.get", "app.storage.set", "app.storage.delete", "app.storage.keys", "app.settings.set", "net.fetch", "integration.request", "clipboard.write", "toast.show", "app.pane.open", "app.pane.close", "app.view.state"])

export interface CallResult<T = unknown> {
  value: T
  revision?: string
  transaction?: string
  replayed?: boolean
}

type Pending = { resolve: (v: CallResult) => void; reject: (e: CmuxError) => void }

export const state = {
  native: null as Native | null,
  nextCallback: 1,
  pending: new Map<number, Pending>(),
  subscriptions: new Map<number, (payload: unknown) => void>(),
  timers: new Map<number, { fn: () => void; repeat: boolean }>(),
  app: { id: "", version: "" },
  /** The active mount's context while its render or event handler runs. */
  context: null as Record<string, unknown> | null,
  /** The active mount's id while its render or event handler runs (a watch's visibility follows it). */
  mount: null as string | null,
  apiVersion: "0.0.0",
  allowedOps: null as Set<string> | null,
  knownOps: null as Set<string> | null,
  /** The gesture token of the user event whose handler is running synchronously, else null. */
  gesture: null as string | null,
  locale: "en",
  strings: {} as Record<string, string>,
  settings: signal<Record<string, unknown>>({})
}

const native = (): Native => {
  if (!state.native) throw new CmuxError("app.host", "the cmux host is not attached")
  return state.native
}

export interface ZoneTime {
  zone: string
  /** Minutes east of UTC at that instant (Tokyo 540, New York -240 in summer). */
  offsetMinutes: number
  /** The zone's short name at that instant (`JST`, `EDT`); a `GMT+9` style name on a host without the zone database's names. */
  abbreviation: string
}

/**
 * `cmux.time.zone(name, at?)`: QuickJS has no Intl and ignores `toLocaleString`'s
 * `timeZone`, so the host answers from its IANA database (`__cmuxAppNative.zone`).
 * Engines with Intl and no native function (JavaScriptCore, test hosts) use Intl.
 */
export function timeZone(name: string, at: number = Date.now()): ZoneTime {
  const zone = String(name)
  const atMs = Number(at)
  const nativeZone = state.native?.zone
  if (nativeZone) {
    const r = JSON.parse(nativeZone.call(state.native, zone, atMs)) as { offsetMinutes?: number; abbreviation?: string; error?: string }
    if (r.error !== undefined) throw new CmuxError("zone.unknown", r.error)
    return { zone, offsetMinutes: r.offsetMinutes ?? 0, abbreviation: r.abbreviation ?? "" }
  }
  const intl = (globalThis as { Intl?: typeof Intl }).Intl
  if (!intl?.DateTimeFormat) throw new CmuxError("operation.unsupported", "this cmux has no time zone database")
  let parts: Intl.DateTimeFormatPart[]
  try {
    parts = new intl.DateTimeFormat("en-US", {
      timeZone: zone, hourCycle: "h23", year: "numeric", month: "numeric", day: "numeric", hour: "numeric", minute: "numeric", second: "numeric", timeZoneName: "short"
    }).formatToParts(new Date(atMs))
  } catch {
    throw new CmuxError("zone.unknown", `${zone} is not an IANA time zone`)
  }
  const part = (type: string) => Number(parts.find((p) => p.type === type)?.value ?? 0)
  const wall = Date.UTC(part("year"), part("month") - 1, part("day"), part("hour"), part("minute"), part("second"))
  const offsetMinutes = Math.round((wall - Math.floor(atMs / 1000) * 1000) / 60_000)
  return { zone, offsetMinutes, abbreviation: parts.find((p) => p.type === "timeZoneName")?.value ?? "" }
}

export function log(level: "debug" | "info" | "warn" | "error", ...parts: unknown[]): void {
  const message = parts.map((p) => (typeof p === "string" ? p : safeJSON(p))).join(" ")
  state.native?.log(level, message)
}

const safeJSON = (v: unknown) => {
  try {
    return JSON.stringify(v)
  } catch {
    return String(v)
  }
}

const aborted = () => new CmuxError("aborted", "the request was cancelled")

/**
 * Calls one catalog op; resolves with `{value, revision, transaction, replayed}`.
 * The gesture sent is, in order: `invocationGesture` (a command's
 * per-invocation `ctx.cmux`, palette-scopes.md 6.7 B2), an explicit
 * `options.gesture`, or the ambient gesture of a user event handler or
 * command running synchronously. The host validates every token.
 */
export function callWith<T = unknown>(name: string, params: unknown, options: CallOptions | undefined, invocationGesture: string | undefined): Promise<CallResult<T>> {
  if (state.knownOps && !state.knownOps.has(name) && !HOST_OPS.has(name)) {
    return Promise.reject(new CmuxError("operation.unsupported", `${name} is not an operation of this cmux version`, { op: name }))
  }
  if (state.allowedOps && !state.allowedOps.has(name) && !HOST_OPS.has(name)) {
    return Promise.reject(new CmuxError("scope.missing", `this app cannot call ${name}`, { op: name }))
  }
  const { signal, ...rest } = (options ?? {}) as CallOptions & Record<string, unknown>
  const gesture = invocationGesture ?? (typeof rest.gesture === "string" ? rest.gesture : undefined) ?? state.gesture ?? undefined
  delete rest.gesture
  if (gesture) rest.gesture = gesture
  if (signal?.aborted) return Promise.reject(aborted())
  const cbId = state.nextCallback++
  return new Promise<CallResult<T>>((resolve, reject) => {
    const onAbort = () => {
      if (state.pending.delete(cbId)) reject(aborted())
    }
    const settle = <A>(fn: (a: A) => void) => (a: A) => {
      signal?.removeEventListener("abort", onAbort)
      fn(a)
    }
    state.pending.set(cbId, { resolve: settle(resolve as (v: CallResult) => void), reject: settle(reject) })
    signal?.addEventListener("abort", onAbort)
    try {
      native().call(name, JSON.stringify(params ?? {}), JSON.stringify(rest), cbId)
    } catch (e) {
      state.pending.delete(cbId)
      signal?.removeEventListener("abort", onAbort)
      reject(e instanceof CmuxError ? e : new CmuxError("app.host", String(e)))
    }
  })
}

export const callRaw = <T = unknown>(name: string, params: unknown = {}, options: CallOptions = {}): Promise<CallResult<T>> => callWith<T>(name, params, options, undefined)

/** Calls one op and resolves with its value. */
export const call = async <T = unknown>(name: string, params?: unknown, options?: CallOptions): Promise<T> => (await callRaw<T>(name, params, options)).value

export function resolveCall(cbId: number, ok: boolean, json: string): void {
  const p = state.pending.get(cbId)
  if (!p) return
  state.pending.delete(cbId)
  let body: Record<string, unknown> = {}
  try {
    body = json ? JSON.parse(json) : {}
  } catch {
    body = { code: "decode.invalid", message: "host returned invalid JSON" }
  }
  if (ok) p.resolve(body as unknown as CallResult)
  else p.reject(new CmuxError(String(body.code ?? "operation.failed"), String(body.message ?? "operation failed"), body.details, body.retryable === true))
}

export function on(stream: string, fn: (payload: unknown) => void, filter: unknown = {}): () => void {
  const subId = native().subscribe(stream, JSON.stringify(filter ?? {}))
  state.subscriptions.set(subId, fn)
  const off = () => {
    if (!state.subscriptions.delete(subId)) return
    state.native?.unsubscribe(subId)
  }
  onCleanup(off)
  return off
}

export function deliverEvent(subId: number, json: string): void {
  const fn = state.subscriptions.get(subId)
  if (!fn) return
  fn(json ? JSON.parse(json) : null)
}

/** How a stream ended: a `StreamEnd` (`reason` completed, canceled, closed, gap or error, with `error` when it is error). */
export interface StreamEnd {
  reason: string
  error?: { code: string; message: string; details?: unknown; retryable?: boolean }
}

/** An open stream (`cmux.terminal.attach(params, onItem)`): the open's answer, its end, and close. */
export interface CmuxStream<T = unknown> {
  readonly value: T
  /** Settles once with the end: the daemon's, or `{reason: "canceled"}` after close(). */
  readonly ended: Promise<StreamEnd>
  close(): void
}

/**
 * Opens stream op `name` (`stream_open`, such as `terminal.attach`): resolves once it is open, then
 * `onItem` gets each item in order. Items come at the pace the app handles them: a render stream
 * that runs ahead skips to its newest frame. A mount's or effect's stream closes with it.
 */
export function streamWith<I = unknown, T = unknown>(name: string, params: unknown, onItem: (item: I) => void, options: CallOptions | undefined, invocationGesture: string | undefined): Promise<CmuxStream<T>> {
  if (state.knownOps && !state.knownOps.has(name)) {
    return Promise.reject(new CmuxError("operation.unsupported", `${name} is not an operation of this cmux version`, { op: name }))
  }
  if (state.allowedOps && !state.allowedOps.has(name)) {
    return Promise.reject(new CmuxError("scope.missing", `this app cannot call ${name}`, { op: name }))
  }
  const host = native()
  if (!host.openStream) return Promise.reject(new CmuxError("operation.unsupported", "this cmux cannot open streams for apps", { op: name }))
  const { signal, ...rest } = (options ?? {}) as CallOptions & Record<string, unknown>
  const gesture = invocationGesture ?? (typeof rest.gesture === "string" ? rest.gesture : undefined) ?? state.gesture ?? undefined
  delete rest.gesture
  if (gesture) rest.gesture = gesture
  if (signal?.aborted) return Promise.reject(aborted())
  let settle: (end: StreamEnd) => void = () => {}
  const ended = new Promise<StreamEnd>((resolve) => (settle = resolve))
  let open = true
  const finish = (end: StreamEnd) => {
    if (!open) return
    open = false
    state.subscriptions.delete(subId)
    signal?.removeEventListener("abort", onAbort)
    settle(end)
  }
  const cbId = state.nextCallback++
  const subId = host.openStream(name, JSON.stringify(params ?? {}), JSON.stringify(rest), cbId)
  state.subscriptions.set(subId, (body) => {
    const b = (body ?? {}) as { item?: I; end?: StreamEnd }
    if ("item" in b) onItem(b.item as I)
    else if (b.end) finish(b.end)
  })
  // Closing frees the stream here and in cmux; it also answers an open still in flight.
  const close = () => {
    if (!open) return
    finish({ reason: "canceled" })
    state.native?.unsubscribe(subId)
  }
  let rejectOpen: (e: unknown) => void = () => {}
  // The signal closes the stream; an open still in flight rejects with `aborted`.
  function onAbort() {
    close()
    if (state.pending.delete(cbId)) rejectOpen(aborted())
  }
  onCleanup(close)
  return new Promise<CmuxStream<T>>((resolve, reject) => {
    rejectOpen = reject
    state.pending.set(cbId, {
      resolve: (r: CallResult) => resolve({ value: r.value as T, ended, close }),
      reject: (e: unknown) => {
        // Closed before the answer: the stream simply ended, canceled.
        if (!open) return resolve({ value: undefined as T, ended, close })
        const error = e instanceof CmuxError ? { code: e.code, message: e.message } : { code: "operation.failed", message: String(e) }
        finish({ reason: "error", error })
        state.native?.unsubscribe(subId)
        reject(e)
      }
    })
    signal?.addEventListener("abort", onAbort)
  })
}

type OpRef = string | { opName: string }
export type Live<T> = Read<T | undefined> & { error: Read<CmuxError | null>; loading: Read<boolean>; refresh: () => void }

/**
 * A signal holding the latest result of a read op. It re-reads when one of
 * `events` fires (default `<family>.changed`); a re-read requested while one is
 * in flight runs once after it, so bursts of events cost at most two reads.
 */
export function live<T = unknown>(op: OpRef, params: unknown = {}, options: { events?: string[]; select?: (v: unknown) => T } = {}): Live<T> {
  const name = typeof op === "string" ? op : op.opName
  const family = name.slice(0, name.lastIndexOf("."))
  const [value, setValue] = signal<T | undefined>(undefined, { equals: () => false })
  const [error, setError] = signal<CmuxError | null>(null)
  const [loading, setLoading] = signal(true)
  let inFlight = false
  let again = false
  const load = () => {
    if (inFlight) {
      again = true
      return
    }
    inFlight = true
    setLoading(true)
    call(name, params)
      .then((v) => {
        batch(() => {
          setValue(options.select ? options.select(v) : (v as T))
          setError(null)
        })
      })
      .catch((e: unknown) => setError(e instanceof CmuxError ? e : new CmuxError("operation.failed", String(e))))
      .finally(() => {
        inFlight = false
        setLoading(false)
        if (again) {
          again = false
          load()
        }
      })
  }
  for (const stream of options.events ?? [`${family}.changed`]) on(stream, load)
  load()
  const read = value as Live<T>
  Object.assign(read, { error, loading, refresh: load })
  return read
}

export function setTimer(ms: number, repeat: boolean, fn: () => void): number {
  const delay = repeat ? Math.max(1000, ms) : Math.max(0, ms)
  const id = native().timer(delay, repeat)
  state.timers.set(id, { fn, repeat })
  onCleanup(() => clearTimer(id))
  return id
}

export function clearTimer(id: number): void {
  if (state.timers.delete(id)) state.native?.clearTimer(id)
}

export function fireTimer(id: number): void {
  const t = state.timers.get(id)
  if (!t) return
  if (!t.repeat) state.timers.delete(id)
  t.fn()
}

export interface FetchResponse {
  status: number
  ok: boolean
  headers: Record<string, string>
  text(): string
  json<T = unknown>(): T
}

/**
 * The tone names every color prop accepts (`tint`, `tone`, `color`, `fill`, ...). The host draws each
 * one with the current theme and follows a theme change live, so a script that uses these never
 * hard-codes a color. `accent` is the emphasis cmux chrome uses (its primary ink, never system blue).
 */
export const theme = Object.freeze({
  accent: "accent",
  text: Object.freeze({ primary: "primary", secondary: "secondary", tertiary: "tertiary" }),
  success: "success",
  warning: "warning",
  danger: "danger",
  separator: "separator",
  hover: "hover",
  selected: "selected"
})

export interface ToastOptions {
  title: string
  message?: string
  /** `success`, `warning`, `danger` or `working` (a spinner until the app's next toast replaces it in place); omitted is a plain notice. */
  tone?: string
}

/** `cmux.state`: the values the last host kept (`init.state`), the signals made so far, and what goes to the host. */
const kept = {
  seed: {} as Record<string, unknown>,
  values: Object.create(null) as Record<string, unknown>,
  signals: new Map<string, { pair: [Read<unknown>, Write<unknown>]; set: Write<unknown> }>(),
  dirty: false
}

/** `__cmuxAppInit`: the values a previous host of this app kept (a reload); every key stays kept until written.
 * A signal the script's top level already made takes its seeded value. */
export function seedKeptState(values: unknown) {
  const seed = values && typeof values === "object" && !Array.isArray(values) ? (values as Record<string, unknown>) : {}
  kept.seed = { ...seed }
  kept.values = { ...kept.values, ...seed }
  let restored = false
  for (const [name, entry] of kept.signals) {
    if (Object.prototype.hasOwnProperty.call(seed, name)) {
      entry.set(seed[name])
      restored = true
    }
  }
  // A top-level signal can be created before init. Its restored value must be
  // mirrored back after seeding, even when no later write occurs.
  if (restored) kept.dirty = true
}

// One message per flush, after every effect settled: the host keeps the last object it got.
onAfterFlush(() => {
  if (!kept.dirty) return
  kept.dirty = false
  const keep = state.native?.keepState
  if (!keep) return
  let json: string
  try {
    json = JSON.stringify(kept.values)
  } catch (e) {
    log("warn", `cmux.state: the values are not JSON (${e instanceof Error ? e.message : String(e)}); not kept`)
    return
  }
  keep.call(state.native, json)
})

/**
 * `cmux.state(key, initial)`: a signal the host keeps across a reload of the app (`cmux ext dev`, a
 * save in a local app's folder). It starts at the value the last host kept under `key`, else at
 * `initial`. Values must be JSON; all keys together at most 64 KiB and 256 keys. In memory only:
 * a crash, an uninstall or a daemon restart starts over (use `cmux.storage` for what must persist).
 * The same key gives the same signal.
 */
export function keptState<T>(key: string, initial: T): [Read<T>, Write<T>] {
  const name = String(key)
  const have = kept.signals.get(name)
  if (have) return have.pair as unknown as [Read<T>, Write<T>]
  const start = Object.prototype.hasOwnProperty.call(kept.seed, name) ? (kept.seed[name] as T) : initial
  const [read, write] = signal<T>(start)
  const keep: Write<T> = (next) => {
    write(next)
    const value = read.peek()
    if (Object.prototype.hasOwnProperty.call(kept.values, name) && Object.is(kept.values[name], value)) return
    Object.defineProperty(kept.values, name, { value, writable: true, enumerable: true, configurable: true })
    kept.dirty = true
    // A write with no reader schedules no flush; the host still hears of it on the next one.
    batch(() => {})
  }
  const pair: [Read<T>, Write<T>] = [read, keep]
  kept.signals.set(name, { pair: pair as unknown as [Read<unknown>, Write<unknown>], set: write as Write<unknown> })
  return pair
}

/** Members other modules add to every `cmux` object (`palette`, `act`); set once by index.ts. */
export const sharedMembers: Record<string, unknown> = {}

/**
 * Builds a `cmux` object whose op calls carry `gesture()` (undefined for the
 * global). The global never carries a gesture; a command's `ctx.cmux` does
 * while the command runs.
 */
export function createCmux(gesture: () => string | undefined): Record<string, unknown> {
  const g = <T = unknown>(name: string, params?: unknown, options?: CallOptions) => callWith<T>(name, params ?? {}, options, gesture())
  const c = async <T = unknown>(name: string, params?: unknown, options?: CallOptions): Promise<T> => (await g<T>(name, params, options)).value

  const netFetch = async (url: string, init: { method?: string; headers?: Record<string, string>; body?: string } = {}): Promise<FetchResponse> => {
    const r = await c<{ status: number; headers?: Record<string, string>; body?: string }>("net.fetch", { url, method: init.method ?? "GET", headers: init.headers ?? {}, body: init.body ?? null })
    const body = r.body ?? ""
    return { status: r.status, ok: r.status >= 200 && r.status < 300, headers: r.headers ?? {}, text: () => body, json: <T>() => JSON.parse(body) as T }
  }

  const opFunction = (name: string) => {
    // A stream op takes an item callback second: `cmux.terminal.attach(params, onItem, options)`.
    const fn = (params?: unknown, second?: unknown, third?: CallOptions) =>
      typeof second === "function" ? streamWith(name, params ?? {}, second as (item: unknown) => void, third, gesture()) : c(name, params, second as CallOptions)
    return Object.assign(fn, { opName: name, raw: (params?: unknown, options?: CallOptions) => g(name, params, options) })
  }

  const familyProxy = (prefix: string): unknown =>
    new Proxy(Object.create(null), {
      get(_t, key) {
        if (typeof key !== "string" || key === "then") return undefined
        return familyOrOp(`${prefix}.${key}`)
      }
    })

  // `cmux.browser.session.open` is a nested family; `cmux.workspace.list` an op.
  // A member is callable as an op and also indexable as a deeper family.
  const familyOrOp = (name: string): unknown =>
    new Proxy(opFunction(name), {
      get(target, key) {
        if (key in target) return (target as unknown as Record<string | symbol, unknown>)[key]
        if (typeof key !== "string" || key === "then") return undefined
        return familyOrOp(`${name}.${key}`)
      }
    })

  const builtins: Record<string, unknown> = {
    call: c,
    callRaw: g,
    stream: <I = unknown, T = unknown>(name: string, params: unknown, onItem: (item: I) => void, options?: CallOptions) => streamWith<I, T>(name, params ?? {}, onItem, options, gesture()),
    live,
    log: (...parts: unknown[]) => log("info", ...parts),
    CmuxError,
    events: { on },
    actions: { run: (id: string, args: Record<string, unknown> = {}) => c("action.run", { id, args }), list: () => c("action.list", {}) },
    storage: {
      get: <T = unknown>(key: string) => c<T | null>("app.storage.get", { key }),
      set: (key: string, value: unknown) => c("app.storage.set", { key, value }),
      delete: (key: string) => c("app.storage.delete", { key }),
      keys: () => c<string[]>("app.storage.keys", {})
    },
    net: { fetch: netFetch },
    integrations: new Proxy(Object.create(null), {
      get: (_t, provider) => (typeof provider === "string" ? { request: (params: Record<string, unknown>) => c("integration.request", { provider, ...params }) } : undefined)
    }),
    timer: { after: (ms: number, fn: () => void) => setTimer(ms, false, fn), every: (ms: number, fn: () => void) => setTimer(ms, true, fn), clear: clearTimer },
    time: { zone: timeZone },
    state: keptState,
    app: {
      get id() {
        return state.app.id
      },
      get version() {
        return state.app.version
      },
      get apiVersion() {
        return state.apiVersion
      },
      get locale() {
        return state.locale
      },
      settings: Object.assign(() => state.settings[0](), {
        set: (values: Record<string, unknown>) => c("app.settings.set", { values })
      }),
      context: () => state.context ?? {},
      /** Opens this app's own pane (`cmux.pane/1`) with `args` (its mount context's `args`) and resolves
       * with what the pane returns through `ctx.close(result)`: `{result, dismissed: false}`, or
       * `{result: null, dismissed: true}` when the person closes the pane first or a newer open replaces this one.
       * Opening the tab is a view change: call it from a user event handler (or pass `options.gesture`). */
      openPane: async (args: Record<string, unknown> = {}, options: CallOptions = {}) => {
        const waiting = c<{ result: unknown; dismissed: boolean }>("app.pane.open", { args })
        try {
          await c("action.run", { id: "app.open", args: { app: state.app.id } }, options)
        } catch (e) {
          await c("app.pane.close", {}).catch(() => undefined)
          await waiting.catch(() => undefined)
          throw e
        }
        return waiting
      }
    },
    theme,
    /** A short notice at the bottom of the window, drawn by the app's own toast presenter. One slot per app: a new toast replaces the app's last. */
    toast: (options: ToastOptions | string) => {
      const o = typeof options === "string" ? { title: options } : options
      const params: Record<string, unknown> = { title: String(o?.title ?? "") }
      if (o?.message) params.message = String(o.message)
      if (o?.tone) params.tone = String(o.tone)
      return c("toast.show", params)
    },
    /** The current user-gesture token: on a command's `ctx.cmux`, the invocation's token while the command runs; otherwise the event token of a user event handler running synchronously; else null. */
    gesture: () => gesture() ?? state.gesture,
    /** The app's string for `key` in the user's locale (strings/<lang>.json), else `fallback`; `{name}` placeholders. */
    t: (key: string, fallbackOrParams?: string | Record<string, unknown>, params?: Record<string, unknown>) => {
      const fallback = typeof fallbackOrParams === "string" ? fallbackOrParams : key
      const values = (typeof fallbackOrParams === "object" ? fallbackOrParams : params) ?? {}
      return (state.strings[key] ?? fallback).replace(/\{(\w+)\}/g, (m, k: string) => (k in values ? String(values[k]) : m))
    }
  }

  return new Proxy(builtins, {
    get(target, key) {
      if (typeof key !== "string") return undefined
      if (key in target) return target[key]
      if (key in sharedMembers) return sharedMembers[key]
      if (key === "then") return undefined
      return familyProxy(key)
    }
  })
}

export const cmux: Record<string, unknown> = createCmux(() => undefined)
