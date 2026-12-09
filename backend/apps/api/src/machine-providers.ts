import type { Env } from "./env.ts"

/**
 * Machine providers, as this Worker sees them: a provider-neutral client. The adapters (which provider, its
 * endpoints and request shapes) are served by the platform Worker over the PLATFORM service binding; this side
 * knows only provider ids, the env names to send with a call, and which of them make a provider ready.
 *
 * `providerCatalog` is read once per isolate (a failed read is retried on the next call). `providerCall` sends one
 * operation with the env values the catalog names, read from this Worker's env (a team's own key already stands in
 * for the deployment's: hand-providers.ts withProviderKey). Without the binding there are no remote providers:
 * the catalog is empty, and the test-only providers (hand-providers.ts, team-vm-driver.ts FakeDriver) remain.
 */

/** A provider call's failure: only the step, the status and a provider code, never a body or a key. */
export class DriverError extends Error {
  constructor(
    readonly code: string,
    message: string,
    /** True when retrying cannot help (configuration, authorization, a deleted VM). */
    readonly final: boolean
  ) {
    super(message)
  }
}

export interface HandCatalogEntry {
  readonly id: string
  readonly keyVar: string | null
  readonly readyWhen: ReadonlyArray<string>
  readonly manageWhen: ReadonlyArray<string>
  readonly probe: boolean
  readonly stub: boolean
}
export interface ProviderCatalog {
  readonly version: 1
  readonly hands: ReadonlyArray<HandCatalogEntry>
  /** The provider of a hand_sandbox row written before rows named their provider. */
  readonly legacyHand: string
  readonly teamVm: { readonly id: string; readonly keyWhen: ReadonlyArray<string> }
  readonly secrets: ReadonlyArray<string>
  /** An env name to the neutral name that stands in for it (older platforms send none). */
  readonly aliases?: Readonly<Record<string, string>>
}

export type ProviderCallInput =
  | { readonly kind: "hand"; readonly provider: string; readonly method: "probe" | "create" | "exec" | "pause" | "remove" | "list"; readonly args: ReadonlyArray<unknown> }
  | { readonly kind: "teamVm"; readonly snapshot: string; readonly method: string; readonly args: ReadonlyArray<unknown> }
  | { readonly kind: "chiefVm"; readonly method: "create" | "network" | "execRoot" | "remove"; readonly args: ReadonlyArray<unknown> }

type CallResult = { readonly ok: true; readonly value: unknown } | { readonly ok: false; readonly error: { readonly code: string; readonly message: string; readonly final: boolean } }

/** The platform Worker's provider surface (its default entrypoint). */
interface ProviderRpc {
  providerCatalog(): Promise<ProviderCatalog>
  providerCall(input: ProviderCallInput & { readonly env: Readonly<Record<string, string>> }): Promise<CallResult>
}

const EMPTY: ProviderCatalog = { version: 1, hands: [], legacyHand: "", teamVm: { id: "", keyWhen: [] }, secrets: [] }
let loaded: ProviderCatalog | undefined
let testPlatform: unknown = null
/** Test only (ENVIRONMENT "test"): the provider surface every caller in this isolate uses, a Durable Object's too. */
export const setTestProviderPlatform = (p: unknown) => {
  testPlatform = p
  loaded = undefined
}
const rpc = (env: Env): ProviderRpc | null =>
  env.ENVIRONMENT === "test" && testPlatform ? (testPlatform as ProviderRpc) : env.PLATFORM ? (env.PLATFORM as unknown as ProviderRpc) : null


/** The platform's provider catalog, once per isolate; empty without the binding or on a failed read (not kept). */
export const providerCatalog = async (env: Env): Promise<ProviderCatalog> => {
  if (loaded) return loaded
  const p = rpc(env)
  if (!p) return EMPTY
  try {
    const c = await p.providerCatalog()
    if (c?.version === 1 && Array.isArray(c.hands)) return (loaded = c)
  } catch (e) {
    console.error(JSON.stringify({ msg: "machine_providers.catalog_failed", error: e instanceof Error ? e.message.slice(0, 200) : "unknown" }))
  }
  return EMPTY
}

/** Every name in `names` is set (non-empty) in `env`, directly or under the neutral name the catalog maps it to. */
export const allSet = (env: Env, names: ReadonlyArray<string>): boolean => {
  const e = env as unknown as Record<string, unknown>
  const alias = loaded?.aliases ?? {}
  return names.length > 0 && names.every((k) => Boolean(e[k]) || Boolean(alias[k] && e[alias[k]!]))
}

/** One provider operation; a DriverError on the platform side is thrown here as one, any other failure as a retryable one. */
export const providerCall = async (env: Env, input: ProviderCallInput): Promise<unknown> => {
  const p = rpc(env)
  if (!p) throw new DriverError("provider.unavailable", "no provider binding on this deployment", true)
  const catalog = await providerCatalog(env)
  const sent: Record<string, string> = {}
  for (const k of catalog.secrets) {
    const v = (env as unknown as Record<string, unknown>)[k]
    if (typeof v === "string" && v) sent[k] = v
  }
  if (env.CLOUD_IDLE_PAUSE) sent.CLOUD_IDLE_PAUSE = env.CLOUD_IDLE_PAUSE
  let r: CallResult
  try {
    r = await p.providerCall({ ...input, env: sent })
  } catch (e) {
    throw new DriverError("provider.failed", `provider call: ${e instanceof Error ? e.message.slice(0, 120) : "no answer"}`, false)
  }
  if (!r.ok) throw new DriverError(r.error.code, r.error.message, r.error.final)
  return r.value
}
