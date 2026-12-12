import type { Env } from "./env.ts"
import { allSet, providerCall, providerCatalog, type HandCatalogEntry } from "./machine-providers.ts"

/**
 * Where a Chief's hand sandbox runs. A hand is provider-agnostic (it is `curl install.sh | sh` on any
 * Linux or macOS host), so a provider only makes a machine, runs the install line in it, pauses or
 * deletes it, and lists the machines this deployment made (for the sweep).
 *
 * This is NOT the cmux Cloud VM product. Hand sandboxes are a separate, user-chosen place to run work;
 * the person picks the provider. Every person also has the bring-your-own path: run the install line
 * with a `sandbox` code in any machine of their own.
 *
 * The adapters are served by the platform (machine-providers.ts): this file turns its catalog into
 * SandboxProviders whose calls go there, each provider with its own hands-only key in this Worker's env.
 */
export interface MadeMachine {
  readonly id: string
  readonly created_at: number
  /** The tags it was made with: the hand and this deployment's origin. */
  readonly hand?: string
  readonly deployment?: string
}

export interface CreateInput {
  /** The provider's machine name (this deployment's prefix + `hand-` + random). */
  readonly name: string
  readonly hand: string
  readonly owner: string
  readonly deployment: string
}

export interface SandboxProvider {
  readonly id: string
  /** The env var holding this provider's hands-only key; a team's own key stands in for it (withProviderKey). */
  readonly keyVar?: string
  /** One cheap read with the key (a team key's test): ok, and the provider's HTTP status (null: no answer). */
  probe?(env: Env): Promise<{ readonly ok: boolean; readonly status: number | null }>
  /** The provider's key and image are set on this deployment (it can make sandboxes). */
  ready(env: Env): boolean
  /** The provider's key is set (it can list and delete what was made, even with no image now). */
  canManage(env: Env): boolean
  create(env: Env, input: CreateInput): Promise<{ id: string } | null>
  /** Runs `command` as root; the exit code, or null when the provider did not answer. */
  exec(env: Env, id: string, command: string, timeoutMs: number): Promise<number | null>
  pause(env: Env, id: string): Promise<boolean>
  /** Deletes by exact id; true once the provider confirms (a missing machine counts). */
  remove(env: Env, id: string): Promise<boolean>
  /** Machines with a hand tag and this deployment's name prefix. */
  list(env: Env, prefix: string): Promise<ReadonlyArray<MadeMachine>>
}

/**
 * The environment with a team's own key in place of the deployment's for `provider` (team-provider-keys.ts):
 * every adapter call reads its key from the env, so a sandbox made, run and deleted with this env is on
 * the team's account. Unknown providers, or ones with no key var, get the env unchanged.
 */
export const withProviderKey = (env: Env, provider: SandboxProvider | null | undefined, key: string): Env => {
  const v = provider?.keyVar
  return v ? ({ ...env, [v]: key } as Env) : env
}

/** A catalog entry as a SandboxProvider whose calls go to the platform; a failed call reads as "no answer". */
const remote = (e: HandCatalogEntry): SandboxProvider => {
  const call = (env: Env, method: "probe" | "create" | "exec" | "pause" | "remove" | "list", args: ReadonlyArray<unknown>) => providerCall(env, { kind: "hand", provider: e.id, method, args })
  const none = async () => {
    throw new Error(`no key configured for the ${e.id} sandbox provider${e.keyVar ? ` (${e.keyVar})` : ""}`)
  }
  if (e.stub) return { id: e.id, ...(e.keyVar ? { keyVar: e.keyVar } : {}), ready: () => false, canManage: () => false, create: none, exec: none, pause: none, remove: none, list: async () => [] }
  return {
    id: e.id,
    ...(e.keyVar ? { keyVar: e.keyVar } : {}),
    ...(e.probe ? { probe: (env: Env) => call(env, "probe", []).then((r) => r as { ok: boolean; status: number | null }, () => ({ ok: false, status: null })) } : {}),
    ready: (env) => allSet(env, e.readyWhen),
    canManage: (env) => allSet(env, e.manageWhen),
    create: (env, input) => call(env, "create", [input]).then((r) => (r as { id: string } | null) ?? null, () => null),
    exec: (env, id, command, timeoutMs) => call(env, "exec", [id, command, timeoutMs]).then((r) => (typeof r === "number" ? r : null), () => null),
    pause: (env, id) => call(env, "pause", [id]).then((r) => r === true, () => false),
    remove: (env, id) => call(env, "remove", [id]).then((r) => r === true, () => false),
    list: (env, prefix) => call(env, "list", [prefix]).then((r) => (Array.isArray(r) ? (r as ReadonlyArray<MadeMachine>) : []), () => [])
  }
}

/**
 * Test only (ENVIRONMENT "test"): a sandbox whose install command is handed to the test, which plays the machine
 * (pairs with the code, dials the hand socket). Never ready on a deployment.
 */
export const testSandboxInstalls: Array<{ readonly code: string; readonly name: string }> = []
const testProvider: SandboxProvider = {
  id: "test",
  ready: (env) => env.ENVIRONMENT === "test",
  canManage: (env) => env.ENVIRONMENT === "test",
  create: async () => ({ id: `test-vm-${crypto.randomUUID().slice(0, 8)}` }),
  exec: async (_env, _id, command) => {
    const m = /--pair (\S+) --name ([A-Za-z0-9._-]+)/.exec(command)
    if (!m) return 1
    testSandboxInstalls.push({ code: m[1]!, name: m[2]! })
    return 0
  },
  pause: async () => true,
  remove: async () => true,
  list: async () => []
}

/** Providers by id, written adapters first (the platform's order), then the test one. */
export const handProviders = async (env: Env): Promise<Readonly<Record<string, SandboxProvider>>> =>
  Object.fromEntries([...(await providerCatalog(env)).hands.map(remote), testProvider].map((p) => [p.id, p]))

/** The written adapters' ids, in order (a team's own keys are tried in this order). */
export const handProviderIds = async (env: Env): Promise<ReadonlyArray<string>> => (await providerCatalog(env)).hands.filter((h) => !h.stub).map((h) => h.id)

/** The provider of a hand_sandbox row written before rows named their provider. */
export const legacyHandProvider = async (env: Env): Promise<string> => (await providerCatalog(env)).legacyHand

/** The provider a person asked for (default: the first ready one), or null when none is ready. */
export const sandboxProvider = async (env: Env, wanted?: string): Promise<SandboxProvider | null> => {
  const all = await handProviders(env)
  if (wanted) return all[wanted]?.ready(env) ? all[wanted]! : null
  // (an unknown or stub provider: the caller answers "not set up"; hand-sandbox.ts names the provider)
  return Object.values(all).find((p) => p.ready(env)) ?? null
}
