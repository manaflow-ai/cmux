// cmux app runtime: engine-neutral (QuickJS-ng, JavaScriptCore, browsers, bun).
// Load order: this file, then the app's `main` (an IIFE that sets
// `__cmuxAppExports`), then the host calls `__cmuxAppInit`. ABI: ../ABI.md.

import {
  cmux,
  CmuxError,
  createCmux,
  deliverEvent,
  fireTimer,
  log,
  resolveCall,
  sharedMembers,
  state,
  type Native,
  seedKeptState,
  call,
} from "./cmux.ts";
import { installCompat } from "./compat-sidebar-data.ts"
import { menuHandler, mount, mountExists, nodeRecord, sendPendingOps, setSceneSink, unmount } from "./materialize.ts"
import { act, palette, paletteCancel, paletteDetail, paletteOpen, setPaletteScopes } from "./palette.ts"
import { batch, computed, effect, flush, onCleanup, signal, untrack, type Write } from "./reactive.ts"
import * as views from "./view.ts"
import { watch, deliverWatch } from "./watch.ts";

const g = globalThis as Record<string, unknown>
/** Each widget mount's now() clock, set by `__cmuxAppTick`. */
const widgetClocks = new Map<string, Write<number>>()
export const RUNTIME_VERSION = "1.6.0"

const exportsOf = (): Record<string, unknown> => (g.__cmuxAppExports as Record<string, unknown> | undefined) ?? {}

const describe = (e: unknown) => (e instanceof Error ? `${e.name === "Error" ? "" : `${e.name}: `}${e.message}` : String(e))

/** Where in the app's script `e` was thrown: its first stack frame in a .js file (main.js:12:5). The runtime has no such file name. */
const scriptLine = (e: unknown) => (e instanceof Error && typeof e.stack === "string" ? (/\(?([^\s()]+\.js:\d+(?::\d+)?)\)?/.exec(e.stack)?.[1] ?? "") : "")

/** Every host entry point: run in a batch so all effects settle and ops leave in one message. */
function entry<T>(name: string, fn: () => T, fallback: T): T {
  try {
    return batch(fn)
  } catch (e) {
    log("error", `${name}: ${describe(e)}`)
    return fallback
  } finally {
    sendPendingOps()
  }
}

/** Runs an event handler; returns what it returned (a promise for an async one), undefined when it threw. */
function runHandler(label: string, fn: (() => unknown) | undefined): unknown {
  if (!fn) return undefined
  try {
    const r = fn()
    if (r && typeof (r as Promise<unknown>).then === "function") (r as Promise<unknown>).catch((e) => log("error", `${label}: ${describe(e)}`))
    return r
  } catch (e) {
    log("error", `${label}: ${describe(e)}`)
    return undefined
  }
}

/**
 * A mount's `ctx.keep(name, initial)` and `ctx.state` (runtime 1.6.0). Writes of one turn leave as one
 * `app.view.state` call after a microtask; a value that is not JSON (a function, a cycle) is logged and not kept.
 */
function keepState(mountId: string, ctx: Record<string, unknown>) {
  const given = ctx.state && typeof ctx.state === "object" && !Array.isArray(ctx.state) ? (ctx.state as Record<string, unknown>) : {}
  ctx.state = given
  const kept: Record<string, unknown> = { ...given }
  const signals = new Map<string, [() => unknown, (next: unknown) => void]>()
  let queued = false
  const send = () => {
    queued = false
    let json: string
    try {
      json = JSON.stringify(kept)
    } catch (e) {
      log("warn", `ctx.keep: the state is not JSON: ${describe(e)}`)
      return
    }
    call("app.view.state", { mount: mountId, state: JSON.parse(json) }).catch((e) => log("warn", `ctx.keep: ${describe(e)}`))
  }
  ctx.keep = <T>(name: string, initial: T) => {
    if (typeof name !== "string" || !name) throw new TypeError("ctx.keep needs a name")
    const existing = signals.get(name)
    if (existing) return existing
    const [read, write] = signal<T>(name in given ? (given[name] as T) : initial)
    const keep: Write<T> = (next) => {
      write(next)
      const value = read.peek()
      if (Object.is(kept[name], value)) return
      kept[name] = value
      if (!queued) {
        queued = true
        void Promise.resolve().then(send)
      }
    }
    const pair: [() => unknown, (next: unknown) => void] = [read, keep as (next: unknown) => void]
    signals.set(name, pair)
    return pair
  }
}

function install() {
  const native = g.__cmuxAppNative as Native | undefined
  if (native) state.native = native
  // Globals for app code (the old custom sidebar API plus `cmux`, `palette` and `act`).
  Object.assign(sharedMembers, { palette, act, watch })
  Object.assign(g, views, { cmux, signal, computed, effect, untrack, onCleanup, CmuxError, palette, act })
  if (typeof g.console === "undefined") {
    g.console = { log: (...a: unknown[]) => log("info", ...a), info: (...a: unknown[]) => log("info", ...a), warn: (...a: unknown[]) => log("warn", ...a), error: (...a: unknown[]) => log("error", ...a), debug: (...a: unknown[]) => log("debug", ...a) }
  }
  installCompat(g)
  setSceneSink((mountId, ops) => state.native?.scene(mountId, JSON.stringify(ops)))

  g.__cmuxAppInit = (initJSON: string) =>
    entry("init", () => {
      if (!state.native && g.__cmuxAppNative) state.native = g.__cmuxAppNative as Native
      const init = JSON.parse(initJSON || "{}") as {
        app?: { id: string; version: string }
        settings?: Record<string, unknown>
        apiVersion?: string
        ops?: string[]
        knownOps?: string[]
        locale?: string
        strings?: Record<string, string>
        paletteScopes?: unknown[]
        state?: Record<string, unknown>
      }
      if (init.app) state.app = init.app
      if (init.apiVersion) state.apiVersion = init.apiVersion
      state.allowedOps = Array.isArray(init.ops) ? new Set(init.ops) : null
      state.knownOps = Array.isArray(init.knownOps) ? new Set(init.knownOps) : null
      state.locale = init.locale ?? "en"
      state.strings = init.strings ?? {}
      setPaletteScopes(init.paletteScopes)
      seedKeptState(init.state)
      state.settings[1](init.settings ?? {})
      return ""
    }, "init failed")

  g.__cmuxAppSetSettings = (json: string) => entry("settings", () => state.settings[1](JSON.parse(json || "{}")), undefined)

  g.__cmuxAppMount = (mountId: string, exportName: string, ctxJSON: string): string => {
    try {
      batch(() => {
        const render = exportsOf()[exportName]
        if (typeof render !== "function") throw new Error(`the app does not export a function named ${exportName}`)
        const ctx = JSON.parse(ctxJSON || "{}")
        widgetClocks.delete(mountId)
        if (ctx && ctx.surface === "widget") {
          // `cmux.widget/1`: the host owns the clock (`__cmuxAppTick`); a render that reads now() redraws on each tick.
          const [now, setNow] = signal<number>(Date.now())
          widgetClocks.set(mountId, setNow)
          ctx.now = now
        }
        // `cmux.pane/1` (the daemon gives every pane mount `args`, null when no open waits): the open's
        // arguments, `close(result)` to answer the opener, `onOpen` and `onClose` (pane_flow.rs).
        const opened: Array<(args: unknown) => void> = []
        if (ctx && typeof ctx === "object" && "args" in ctx) {
          ctx.close = (result?: unknown) => call("app.pane.close", { mount: mountId, result: result ?? null })
          ctx.onOpen = (fn: (args: unknown) => void) => void opened.push(fn)
          ctx.onClose = (fn: () => void) => onCleanup(fn)
        }
        // Kept state (`app.view.state`, cmux-tui-core apps/view_state.rs): `ctx.keep(name, initial)` is a signal
        // whose value the daemon keeps with the mount, so a hot reload (`cmux ext dev`), a host restart or a Reload
        // renders it again. `ctx.state` is what this mount got back.
        if (ctx && typeof ctx === "object") keepState(mountId, ctx)
        state.context = ctx
        state.mount = mountId
        mount(mountId, () => render(ctx), ctx)
        if (ctx?.args != null) for (const fn of opened) fn(ctx.args)
        state.context = null
        state.mount = null
      })
      return ""
    } catch (e) {
      state.context = null
      state.mount = null
      widgetClocks.delete(mountId)
      unmount(mountId)
      const at = scriptLine(e)
      const message = at ? `${describe(e)} (${at})` : describe(e)
      log("error", `mount ${exportName}: ${message}`)
      return message || "render failed"
    } finally {
      sendPendingOps()
    }
  }

  g.__cmuxAppUnmount = (mountId: string) =>
    entry("unmount", () => {
      widgetClocks.delete(mountId)
      unmount(mountId)
    }, undefined)
  /** A widget mount's host-owned tick (`cmux.widget/1`): its now() clock moves to `nowMs`; an unknown mount is ignored. */
  g.__cmuxAppTick = (mountId: string, nowMs: number) =>
    entry("tick", () => {
      if (Number.isFinite(nowMs)) widgetClocks.get(mountId)?.(nowMs)
    }, undefined)

  g.__cmuxAppDispatch = (mountId: string, nodeId: string, event: string, payloadJSON: string) => {
    // A TextField's submit or cancel settles after its handler's writes have flushed (`settle`).
    let settle: (() => void) | undefined
    entry("dispatch", () => {
      if (!mountExists(mountId)) return
      const record = nodeRecord(nodeId)
      if (!record || record.mount.id !== mountId) return
      const payload = payloadJSON ? JSON.parse(payloadJSON) : {}
      // The host attests user events with a gesture token; it is ambient only while the handler runs synchronously.
      state.gesture = typeof payload.gesture === "string" ? payload.gesture : null
      state.context = record.mount.context
      state.mount = mountId
      try {
        settle = dispatchEvent(record, event, payload)
      } finally {
        state.gesture = null
        state.context = null
        state.mount = null
      }
    }, undefined)
    settle?.()
  }

  /** After a TextField's submit or cancel: the app's `text` goes back to the field when it differs from
   * what the field shows (materialize.ts `settle`), once the handler is done: now for a synchronous one,
   * when its promise settles for an async one, so a field whose app saves first keeps the typed text
   * meanwhile. */
  function textSettle(record: NonNullable<ReturnType<typeof nodeRecord>>, result: unknown): (() => void) | undefined {
    const settle = record.settle
    if (!settle) return undefined
    const run = () => entry("settle", settle, undefined)
    if (result && typeof (result as Promise<unknown>).then === "function") {
      ;(result as Promise<unknown>).then(run, run)
      return undefined
    }
    return run
  }

  function dispatchEvent(record: NonNullable<ReturnType<typeof nodeRecord>>, event: string, payload: Record<string, any>): (() => void) | undefined {
      switch (event) {
        case "menu":
          runHandler("menu", menuHandler(record, Array.isArray(payload.path) ? payload.path : []) as (() => unknown) | undefined)
          break
        case "move": {
          const h = record.handlers.move as ((id: string, index: number, extra: unknown) => unknown) | undefined
          runHandler("move", h && (() => h(String(payload.id), Number(payload.index), payload.extra ?? {})))
          break
        }
        case "dragChange": {
          const h = record.handlers.dragChange as ((s: unknown) => unknown) | undefined
          runHandler("dragChange", h && (() => h(payload.state ?? null)))
          break
        }
        case "change": {
          // Toggle and Slider: the new value, typed as the node's kind expects.
          const h = record.handlers.change as ((v: unknown) => unknown) | undefined
          // A value of the wrong shape is dropped, never coerced (no "false" read as true, no NaN).
          const raw = payload.value
          const typed =
            record.kind === "Toggle"
              ? typeof raw === "boolean" ? raw : typeof raw === "number" ? raw !== 0 : undefined
              : typeof raw === "number" ? raw : typeof raw === "string" && raw.trim() !== "" ? Number(raw) : undefined
          if (typed === undefined || (typeof typed === "number" && !Number.isFinite(typed))) break
          runHandler("change", h && (() => h(typed)))
          break
        }
        case "submit":
        case "edit": {
          // The field's text before its handler runs: the app's value goes back to the field only when
          // it differs (materialize.ts `shown`), so an edit is never echoed.
          if (typeof payload.text === "string") record.shown?.(payload.text)
          const h = record.handlers[event] as ((t: string) => unknown) | undefined
          const result = runHandler(event, h && (() => h(String(payload.text ?? ""))))
          return event === "submit" && typeof payload.text === "string" ? textSettle(record, result) : undefined
        }
        default: {
          // A TextField's cancel carries the text it shows, as submit does.
          const text = event === "cancel" && typeof payload.text === "string" ? payload.text : undefined
          if (text !== undefined) record.shown?.(text)
          const result = runHandler(event, record.handlers[event] as (() => unknown) | undefined)
          return text !== undefined ? textSettle(record, result) : undefined
        }
      }
      return undefined
  }

  // ctxJSON (optional): `{gesture?}`. A gesture is the host-minted user-gesture token of this invocation
  // (palette-scopes.md 6.7 B2): calls through `ctx.cmux` carry it until the command settles; the global
  // `cmux` does not carry it (an app may still pass `{gesture: ctx.gesture}` explicitly, like a token from cmux.gesture()).
  g.__cmuxAppRunCommand = (exportName: string, argsJSON: string, cbId: number, ctxJSON?: string) =>
    entry("command", () => {
      const fn = exportsOf()[exportName]
      let live = true
      const done = (ok: boolean, body: unknown) => {
        live = false
        state.native?.commandDone(cbId, ok, JSON.stringify(body ?? null))
      }
      if (typeof fn !== "function") return done(false, { code: "export.missing", message: `the app does not export ${exportName}` })
      const failure = (e: unknown) => (e instanceof CmuxError ? { code: e.code, message: e.message, details: e.details ?? null } : { code: "command.failed", message: describe(e) })
      try {
        const invocation = (ctxJSON ? JSON.parse(ctxJSON) : {}) as { gesture?: unknown }
        const gesture = typeof invocation.gesture === "string" && invocation.gesture ? invocation.gesture : undefined
        const ctx = { app: state.app, gesture, cmux: createCmux(() => (live ? gesture : undefined)) }
        const r = fn(JSON.parse(argsJSON || "{}"), ctx)
        Promise.resolve(r).then(
          (v) => done(true, { value: v ?? null }),
          (e) => done(false, failure(e))
        )
      } catch (e) {
        done(false, failure(e))
      }
    }, undefined)

  g.__cmuxAppPaletteOpen = (scopeId: string, kind: string, query: string, generation: number, ctxJSON: string, reqId: number): string =>
    entry("paletteOpen", () => paletteOpen(scopeId, kind, query, generation, ctxJSON, reqId), "palette open failed")
  g.__cmuxAppPaletteCancel = (reqId: number) => entry("paletteCancel", () => paletteCancel(reqId), undefined)
  g.__cmuxAppPaletteDetail = (scopeId: string, itemId: string, reqId: number) => entry("paletteDetail", () => paletteDetail(scopeId, itemId, reqId), undefined)

  g.__cmuxAppResolve = (cbId: number, ok: boolean, json: string) => entry("resolve", () => resolveCall(cbId, ok, json), undefined)
  g.__cmuxAppEvent = (subId: number, json: string) => entry("event", () => deliverEvent(subId, json), undefined)
  g.__cmuxAppWatch = (watchId: number, json: string) => entry("watch", () => deliverWatch(watchId, json), undefined)
  g.__cmuxAppTimer = (timerId: number) => entry("timer", () => fireTimer(timerId), undefined)
  /** Hosts call this after draining the microtask queue when they want pending effects flushed now. */
  g.__cmuxAppFlush = () => entry("flush", flush, undefined)
  g.__cmuxAppRuntimeVersion = RUNTIME_VERSION
}

install()
