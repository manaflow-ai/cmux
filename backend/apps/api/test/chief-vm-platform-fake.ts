import { freestyleIdleSeconds } from "../src/auto-pause.ts"
import { BackgroundLost, BACKGROUND_AFTER, settleBackground } from "../src/chief-brain-cc/background.ts"
import { onTestFinished } from "vitest"
import { setTestProviderPlatform } from "../src/machine-providers.ts"
import type { SentCall } from "./machine-providers-fake.ts"

/**
 * The platform's chiefVm operations (cmux-platform src/server/apiProviders/chiefVm) for the Claude Code route's tests:
 * each call makes the same vendor HTTP requests the platform makes, so the vendor fake (chief-brain-cc-fake.ts) still
 * sees and answers them. Only the env the catalog lists reaches it, as on the platform.
 */
type Env = Readonly<Record<string, string>>
/** The platform's own customer tag (cmux-platform apiProviders/customer.ts). */
const freestyleCustomer = (owner: string | null | undefined) => (owner && /^[A-Za-z0-9_.:@-]{1,128}$/.test(owner) ? { customer: { customerId: owner } } : {})
type Result = { ok: true; value: unknown } | { ok: false; error: { code: string; message: string; final: boolean } }
const READS = ["CHIEF_CC_FREESTYLE_API_KEY", "CHIEF_CC_FREESTYLE_API_URL", "CHIEF_CC_VM_API_KEY", "CHIEF_CC_VM_API_URL", "CHIEF_CC_SNAPSHOT", "CLOUD_IDLE_PAUSE"]
const key = (env: Env) => env.CHIEF_CC_VM_API_KEY || env.CHIEF_CC_FREESTYLE_API_KEY || ""
const base = (env: Env) => (env.CHIEF_CC_VM_API_URL || env.CHIEF_CC_FREESTYLE_API_URL || "https://api.freestyle.sh").replace(/\/+$/, "")
const call = (env: Env, method: string, path: string, body?: unknown, headers: Record<string, string> = {}) =>
  fetch(`${base(env)}${path}`, { method, redirect: "manual", headers: { ...headers, authorization: `Bearer ${key(env)}`, "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) })
const fail = (code: string, message: string): Result => ({ ok: false, error: { code, message, final: false } })

const chiefVm = async (env: Env, method: string, args: ReadonlyArray<any>): Promise<Result> => {
  if (!key(env)) return { ok: false, error: { code: "chief_vm.provider_refused", message: "no turn-machine key was sent", final: true } }
  const vm = typeof args[0] === "string" ? encodeURIComponent(args[0]) : ""
  if (method === "create") {
    const x = args[0] as { name: string; runMs: number; meta: { agent: string; owner: string | null; conversation: string; run: string } }
    const res = await call(env, "POST", "/v5/vms", {
      slug: x.name,
      snapshotId: env.CHIEF_CC_SNAPSHOT,
      idleTimeoutSeconds: freestyleIdleSeconds(env, 300),
      maxRunSeconds: x.runMs / 1000 + 300,
      ttlSeconds: x.runMs / 1000 + 900,
      automaticRestart: false,
      metadata: { cmux_chief_cc: x.meta.agent, cmux_conversation: x.meta.conversation, cmux_run: x.meta.run },
      ...freestyleCustomer(x.meta.owner),
      firewall: { rules: [{ action: "allow", source: {}, destination: { public: true } }] }
    })
    const body = (await res.json().catch(() => null)) as { id?: string; vmId?: string } | null
    const id = body?.id ?? body?.vmId
    return res.ok && id ? { ok: true, value: id } : fail("chief_vm.create", `create VM: ${res.status}`)
  }
  if (method === "network") {
    const res = await call(env, "GET", `/v5/vms/${vm}`)
    if (!res.ok) return void (await res.body?.cancel()), { ok: true, value: null }
    const r = (await res.json().catch(() => null)) as { ipMode?: unknown; egressIpv4?: unknown; egressIpv6?: unknown } | null
    const str = (x: unknown) => (typeof x === "string" ? x : null)
    return { ok: true, value: { vm: args[0], ip_mode: str(r?.ipMode), egress_ipv4: str(r?.egressIpv4), egress_ipv6: str(r?.egressIpv6) } }
  }
  if (method === "execRoot") {
    const [, command, stdin, timeoutMs] = args as [string, string, string | null, number]
    const sent = await call(env, "POST", `/v5/vms/${vm}/exec-await`, { command, timeoutMs, linuxUser: "root", ...(stdin ? { stdin } : {}) }, stdin ? {} : BACKGROUND_AFTER)
    let res = sent
    if (!stdin) {
      try {
        res = (await settleBackground(sent, base(env), { authorization: `Bearer ${key(env)}` }, Date.now() + timeoutMs + 15_000)).res
      } catch (e) {
        return fail("chief_vm.exec_lost", e instanceof BackgroundLost && e.outage ? `exec: ${e.message}` : "exec: no answer by the deadline (the command may have run)")
      }
    }
    if (res.status !== 200) return void (await res.body?.cancel()), fail("chief_vm.exec", `exec: ${res.status}`)
    const r = (await res.json().catch(() => ({}))) as { statusCode?: unknown; stdout?: unknown }
    return { ok: true, value: { exit: typeof r.statusCode === "number" ? r.statusCode : 124, stdout: typeof r.stdout === "string" ? r.stdout : "" } }
  }
  if (method === "remove") {
    const res = await call(env, "DELETE", `/v5/vms/${vm}`)
    await res.body?.cancel()
    return { ok: true, value: res.ok || res.status === 404 }
  }
  const id = (x: unknown) => encodeURIComponent(String(x))
  const status = async (res: Response) => (await res.body?.cancel(), res.status)
  if (method === "identity.create") {
    const res = await call(env, "POST", "/v5/identities", {})
    const body = (await res.json().catch(() => null)) as { id?: unknown } | null
    return { ok: true, value: { status: res.status, id: res.ok && typeof body?.id === "string" ? body.id : null } }
  }
  if (method === "identity.get") return { ok: true, value: await status(await call(env, "GET", `/v5/identities/${id(args[0])}`)) }
  if (method === "identity.remove") return { ok: true, value: await status(await call(env, "DELETE", `/v5/identities/${id(args[0])}`)) }
  if (method === "grant.add") return { ok: true, value: await status(await call(env, "POST", `/v5/identities/${id(args[0])}/permissions/vm`, { vmId: args[1], allowedLinuxUsers: args[2] })) }
  if (method === "grant.remove") return { ok: true, value: await status(await call(env, "DELETE", `/v5/identities/${id(args[0])}/permissions/vm/${id(args[1])}`)) }
  if (method === "token.revoke") return { ok: true, value: await status(await call(env, "DELETE", `/v5/identities/${id(args[0])}/tokens/${id(args[1])}`)) }
  if (method === "token.mint") {
    const res = await call(env, "POST", `/v5/identities/${id(args[0])}/tokens`, { expiresAt: new Date(Number(args[1])).toISOString() })
    const body = (await res.json().catch(() => null)) as { id?: unknown; token?: unknown } | null
    const ok = res.ok && typeof body?.token === "string" && typeof body.id === "string"
    return { ok: true, value: { status: res.status, id: ok ? body!.id : null, token: ok ? body!.token : null } }
  }
  if (method === "execAs") {
    const x = args[0] as { vm: string; token: string; command: string; timeoutMs: number; user: string; env?: Record<string, string>; stdin?: string }
    const HEADER = "x-freestyle-identity-access-token"
    const sent = await fetch(`${base(env)}/v5/vms/${id(x.vm)}/exec-await`, { method: "POST", redirect: "manual", headers: { ...BACKGROUND_AFTER, [HEADER]: x.token, "content-type": "application/json" }, body: JSON.stringify({ command: x.command, timeoutMs: x.timeoutMs, linuxUser: x.user, ...(x.env ? { env: x.env } : {}), ...(x.stdin ? { stdin: x.stdin } : {}) }) })
    let settled: { res: Response; polled: boolean }
    try {
      settled = await settleBackground(sent, base(env), { [HEADER]: x.token }, Date.now() + x.timeoutMs + 15_000)
    } catch (e) {
      return fail("chief_vm.exec_lost", e instanceof BackgroundLost && e.outage ? `POST /exec-await: ${e.message}` : "POST /exec-await: no answer by the deadline (the command may have run)")
    }
    const r = (await settled.res.json().catch(() => ({}))) as { statusCode?: unknown; stdout?: unknown; stderr?: unknown; message?: unknown }
    return { ok: true, value: { status: settled.res.status, polled: settled.polled, exit: typeof r.statusCode === "number" ? r.statusCode : 124, stdout: typeof r.stdout === "string" ? r.stdout : "", stderr: typeof r.stderr === "string" ? r.stderr : "", message: typeof r.message === "string" ? r.message.slice(0, 200) : null } }
  }
  // Files and snapshots (cmux-platform chiefVm/files.ts): each a Reply of status, JSON body, message (and a read's bytes).
  const reply = async (res: Response) => {
    const json = await res.json().catch(() => null)
    const m = (json as { message?: unknown } | null)?.message
    return { status: res.status, json, message: typeof m === "string" ? m.slice(0, 300) : null }
  }
  const fsAt = (vm: unknown) => `/v5/vms/${id(vm)}/fs`
  const q = (path: unknown) => `?${new URLSearchParams({ path: String(path) })}`
  if (method === "fs.read") {
    const [vmId, path, offset, length] = args as [string, string, number, number]
    const res = await call(env, "GET", `${fsAt(vmId)}/read${q(path)}`, undefined, { range: `bytes=${offset}-${offset + length - 1}` })
    if (res.status === 416) return void (await res.body?.cancel()), { ok: true, value: { status: 416, json: null, message: null } }
    if (!res.ok) return { ok: true, value: await reply(res) }
    const bytes = new Uint8Array(await res.arrayBuffer())
    let bin = ""
    for (const c of bytes) bin += String.fromCharCode(c)
    return { ok: true, value: { status: res.status, json: null, message: null, data: btoa(bin), range: res.headers.get("content-range") } }
  }
  if (method === "fs.write") return { ok: true, value: await reply(await call(env, "PUT", `${fsAt(args[0])}/write`, { path: args[1], content: args[2], encoding: "base64", ...(args[3] != null ? { mode: args[3] } : {}) })) }
  if (method === "fs.look") return { ok: true, value: await reply(await call(env, "GET", `${fsAt(args[0])}/${args[1]}${q(args[2])}`)) }
  if (method === "fs.change") return { ok: true, value: await reply(args[1] === "mkdir" ? await call(env, "POST", `${fsAt(args[0])}/mkdir`, { path: args[2] }) : await call(env, "DELETE", `${fsAt(args[0])}/remove${q(args[2])}`)) }
  if (method === "fs.uploadBegin") return { ok: true, value: await reply(await call(env, "POST", `${fsAt(args[0])}/uploads`, args[1])) }
  if (method === "fs.uploadChunk") {
    const bytes = Uint8Array.from(atob(String(args[3])), (c) => c.charCodeAt(0))
    const res = await fetch(`${base(env)}${fsAt(args[0])}/uploads/${id(args[1])}?offset=${args[2]}`, { method: "PUT", redirect: "manual", headers: { authorization: `Bearer ${key(env)}`, "content-type": "application/octet-stream" }, body: bytes })
    return { ok: true, value: await reply(res) }
  }
  if (method === "fs.upload") {
    const u = `${fsAt(args[0])}/uploads/${id(args[1])}`
    return { ok: true, value: await reply(args[2] === "status" ? await call(env, "GET", u) : args[2] === "commit" ? await call(env, "POST", `${u}/commit`, {}) : await call(env, "DELETE", u)) }
  }
  if (method === "snapshot.take") return { ok: true, value: await reply(await call(env, "POST", `/v5/vms/${id(args[0])}/snapshot`, { ttlSeconds: args[1], ...(args[2] ? { displayName: args[2] } : {}) })) }
  if (method === "snapshot.get") return { ok: true, value: await reply(await call(env, "GET", `/v5/snapshots/${id(args[0])}`)) }
  if (method === "snapshot.rename") return { ok: true, value: await reply(await call(env, "PATCH", `/v5/snapshots/${id(args[0])}`, { displayName: args[1] })) }
  if (method === "snapshot.remove") return { ok: true, value: await reply(await call(env, "DELETE", `/v5/snapshots/${id(args[0])}`)) }
  // The Chief's sandboxes' lifecycle (cmux-platform chiefVm/sandbox.ts).
  const orNull = async (p: Promise<Response>) => p.then(reply, () => null)
  if (method === "sandbox.create") {
    const x = args[0] as { name: string; snapshot: string; idleSeconds: number; ttlSeconds: number; settings: Record<string, unknown>; metadata: Record<string, string>; owner: string | null }
    return { ok: true, value: await reply(await call(env, "POST", "/v5/vms", { slug: x.name, snapshotId: x.snapshot, idleTimeoutSeconds: freestyleIdleSeconds(env, x.idleSeconds), ttlSeconds: x.ttlSeconds, automaticRestart: false, ...x.settings, metadata: x.metadata, ...freestyleCustomer(x.owner), firewall: { rules: [{ action: "allow", source: {}, destination: { public: true } }] } })) }
  }
  if (method === "sandbox.get") return { ok: true, value: await orNull(call(env, "GET", `/v5/vms/${id(args[0])}`)) }
  if (method === "sandbox.listPage") return { ok: true, value: await orNull(call(env, "GET", `/v5/vms?limit=100&offset=${Number(args[0])}`)) }
  if (method === "sandbox.start") return { ok: true, value: await reply(await call(env, "POST", `/v5/vms/${id(args[0])}/start`, {})) }
  if (method === "sandbox.resize") {
    const w = (args[1] ?? {}) as { cpu?: number; memory_mb?: number; disk_gb?: number }
    return { ok: true, value: await reply(await call(env, "POST", `/v5/vms/${id(args[0])}/resize`, { ...(w.cpu !== undefined ? { cpu: w.cpu } : {}), ...(w.memory_mb !== undefined ? { memory: w.memory_mb } : {}), ...(w.disk_gb !== undefined ? { storage: w.disk_gb * 1024 } : {}) })) }
  }
  if (method === "sandbox.update") return { ok: true, value: await reply(await call(env, "PATCH", `/v5/vms/${id(args[0])}`, args[1])) }
  if (method === "sandbox.pause") return { ok: true, value: await orNull(call(env, "POST", `/v5/vms/${id(args[0])}/pause`, {})) }
  if (method === "sandbox.remove") return { ok: true, value: await orNull(call(env, "DELETE", `/v5/vms/${id(args[0])}`)) }
  return { ok: false, error: { code: "chief_vm.unknown_method", message: `no chiefVm method ${method}`, final: true } }
}

/**
 * Installs, for the running test, a provider platform that answers only chiefVm calls (no hand or team VM providers,
 * as without a binding), and returns every call it got. fakeCloud (chief-brain-cc-fake.ts) installs it.
 */
export const useChiefVmPlatform = () => {
  const calls: Array<SentCall> = []
  const platform = {
    providerCatalog: async () => ({ version: 1, hands: [], legacyHand: "", teamVm: { id: "", keyWhen: [] }, secrets: READS }),
    providerCall: async (input: SentCall): Promise<Result> => {
      calls.push(input)
      if (input.kind !== "chiefVm") return { ok: false, error: { code: "unexpected", message: `unexpected ${input.kind} call`, final: true } }
      return chiefVm(input.env, input.method, input.args)
    }
  }
  setTestProviderPlatform(platform)
  onTestFinished(() => setTestProviderPlatform(null))
  return calls
}
