#!/usr/bin/env bun
import { readFileSync } from "node:fs"
import { FlagsClient, normalizeEnv, parseTtlToIso, type FlagEnv } from "./client.ts"

/**
 * cmux-next feature flags CLI (`scripts/cmux-flags` / `bun scripts/cmux-next/flags/cli.ts`).
 *
 * Examples:
 *   scripts/cmux-flags list --env prod
 *   scripts/cmux-flags create onboarding-pricing-wall-release --kind boolean --owner lawrencecchen --review-by 2027-03-07 --default false --description "Shows Pricing Wall after Make cmux yours" --reason "initial setup"
 *   scripts/cmux-flags rollout onboarding-pricing-wall-release --env staging --percent 25 --reason "staged beta"
 *   scripts/cmux-flags override onboarding-mobile-qr-release --env prod --subject install:inst_1 --value true --ttl 7d --reason "dogfood"
 *   scripts/cmux-flags simulate --env prod --install-id inst_1 --channel nightly --platform macos --app-version 0.95.0
 *   scripts/cmux-flags promote onboarding-pricing-wall-release --from staging --to prod --reason "promote after staging green"
 *   scripts/cmux-flags rollback onboarding-pricing-wall-release --env prod --revision 1 --reason "revert"
 */

export interface ParsedArgs {
  readonly positionals: Array<string>
  readonly flags: Record<string, Array<string>>
  readonly bools: Set<string>
}

const BOOL_FLAGS = new Set(["on", "off", "stale", "help", "json"])

export const parseArgs = (argv: ReadonlyArray<string>): ParsedArgs => {
  const positionals: Array<string> = []
  const flags: Record<string, Array<string>> = {}
  const bools = new Set<string>()
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!
    if (!a.startsWith("--")) {
      positionals.push(a)
      continue
    }
    const eq = a.indexOf("=")
    if (eq > 0) {
      const k = a.slice(2, eq)
      ;(flags[k] ??= []).push(a.slice(eq + 1))
      continue
    }
    const k = a.slice(2)
    if (BOOL_FLAGS.has(k)) {
      bools.add(k)
      continue
    }
    const next = argv[i + 1]
    if (next === undefined || next.startsWith("--")) {
      bools.add(k)
    } else {
      ;(flags[k] ??= []).push(next)
      i++
    }
  }
  return { positionals, flags, bools }
}

const opt = (p: ParsedArgs, name: string): string | undefined => p.flags[name]?.[p.flags[name]!.length - 1]
const req = (p: ParsedArgs, name: string): string => {
  const v = opt(p, name)
  if (!v) throw new Error(`--${name} is required`)
  return v
}
const parseJsonArg = (raw: string, label: string): unknown => {
  try {
    return JSON.parse(raw)
  } catch {
    throw new Error(`${label} must be valid JSON (got: ${raw})`)
  }
}

const ONBOARDING_SEED_FLAGS = [
  {
    key: "onboarding-pricing-wall-release",
    kind: "boolean",
    description: "Shows the Pricing Wall after Make cmux yours in cmux-next onboarding.",
    owner: "lawrencecchen",
    reviewBy: "2027-03-07",
    tags: ["onboarding", "pricing"],
    defaultValue: false
  },
  {
    key: "onboarding-mobile-qr-release",
    kind: "boolean",
    description: "Shows the iOS QR screen (TestFlight) after Computer Use in cmux-next onboarding.",
    owner: "lawrencecchen",
    reviewBy: "2027-03-07",
    tags: ["onboarding", "ios"],
    defaultValue: false
  },
  {
    key: "onboarding-cloud-release",
    kind: "boolean",
    description: "Shows the cmux Cloud onboarding flow in cmux-next onboarding.",
    owner: "lawrencecchen",
    reviewBy: "2027-03-07",
    tags: ["onboarding", "cloud"],
    defaultValue: false
  }
] as const

export const runCli = async (
  argv: ReadonlyArray<string>,
  deps: { fetcher?: typeof fetch; stdout?: (s: string) => void } = {}
): Promise<number> => {
  const out = deps.stdout ?? ((s: string) => console.log(s))
  const p = parseArgs(argv)
  const cmd = p.positionals[0]
  if (!cmd || cmd === "help" || p.bools.has("help")) {
    out([
      "Usage: cmux-flags <command> [options]",
      "",
      "Commands:",
      "  list [--env dev|staging|prod] [--stale] [--tag <t>] [--status <s>]",
      "  get <key> [--env dev|staging|prod]",
      "  create <key> --kind boolean|multivariate|json --owner <gh> --review-by YYYY-MM-DD --default <json> --description <text> --reason <text>",
      "  update <key> [--description ...] [--owner ...] [--review-by ...] [--status ...]",
      "  rollout <key> --env <env> (--on | --off | --percent <0..100>) --reason <text>",
      "  set-config <key> --env <env> --file <config.json> --reason <text>",
      "  override <key> --env <env> --subject <type:id> --value <json> [--ttl 7d] --reason <text>",
      "  unoverride <key> --env <env> --subject <type:id>",
      "  simulate --env <env> [--key <k>] [--install-id ...] [--user-id ...] [--team-id ...] [--channel ...] [--platform ...] [--app-version ...] [--trait k=v]",
      "  history <key> --env <env> [--limit 30]",
      "  rollback <key> --env <env> --revision <n> --reason <text>",
      "  promote <key> --from <env> --to <env> --reason <text>",
      "  segment list | set <key> --description <text> --file <rules.json> | delete <key>",
      "  seed-onboarding [--env dev|staging|prod]"
    ].join("\n"))
    return 0
  }

  const env: FlagEnv = normalizeEnv(opt(p, "env") ?? opt(p, "to") ?? "development")
  const client = new FlagsClient({
    env,
    origin: opt(p, "origin"),
    token: opt(p, "token"),
    actor: opt(p, "actor"),
    actorKind: "cli",
    fetcher: deps.fetcher
  })

  if (cmd === "list") {
    const res = await client.listFlags({ env, stale: p.bools.has("stale"), tag: opt(p, "tag"), status: opt(p, "status") })
    out(JSON.stringify(res, null, 2))
    return 0
  }
  if (cmd === "get") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags get <key>")
    out(JSON.stringify(await client.getFlag(key), null, 2))
    return 0
  }
  if (cmd === "create") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags create <key> ...")
    const tags = opt(p, "tags")?.split(",").map((s) => s.trim()).filter(Boolean) ?? []
    const res = await client.createFlag({
      key,
      kind: req(p, "kind"),
      description: req(p, "description"),
      owner: req(p, "owner"),
      reviewBy: req(p, "review-by"),
      defaultValue: parseJsonArg(req(p, "default"), "--default"),
      tags,
      ...(opt(p, "bucketing-unit") ? { bucketingUnit: opt(p, "bucketing-unit") } : {}),
      reason: opt(p, "reason") ?? "create flag via cli"
    })
    out(JSON.stringify(res, null, 2))
    return 0
  }
  if (cmd === "update") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags update <key> ...")
    const patch: Record<string, unknown> = {}
    if (opt(p, "description")) patch.description = opt(p, "description")
    if (opt(p, "owner")) patch.owner = opt(p, "owner")
    if (opt(p, "review-by")) patch.reviewBy = opt(p, "review-by")
    if (opt(p, "status")) patch.status = opt(p, "status")
    if (opt(p, "tags")) patch.tags = opt(p, "tags")!.split(",").map((s) => s.trim()).filter(Boolean)
    if (opt(p, "default")) patch.defaultValue = parseJsonArg(opt(p, "default")!, "--default")
    out(JSON.stringify(await client.updateFlag(key, patch), null, 2))
    return 0
  }
  if (cmd === "rollout") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags rollout <key> --env <env> (--on | --off | --percent N) --reason ...")
    const reason = req(p, "reason")
    const input: { enabled?: boolean; percentage?: number; salt?: string; reason: string } = { reason }
    if (p.bools.has("on")) { input.enabled = true; input.percentage = 100 }
    else if (p.bools.has("off")) { input.enabled = false }
    else if (opt(p, "percent") !== undefined) {
      const pct = Number(opt(p, "percent"))
      if (!Number.isFinite(pct) || pct < 0 || pct > 100) throw new Error(`--percent must be a number in [0, 100] (got: ${opt(p, "percent")})`)
      input.enabled = true
      input.percentage = pct
    }
    else throw new Error("specify --on, --off, or --percent <0..100>")
    if (opt(p, "salt")) input.salt = opt(p, "salt")
    out(JSON.stringify(await client.rollout(key, env, input), null, 2))
    return 0
  }
  if (cmd === "set-config") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags set-config <key> --env <env> --file <json> --reason ...")
    const cfg = JSON.parse(readFileSync(req(p, "file"), "utf8")) as Record<string, unknown>
    out(JSON.stringify(await client.setConfig(key, env, { ...cfg, reason: req(p, "reason") }), null, 2))
    return 0
  }
  if (cmd === "override") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags override <key> --env <env> --subject type:id --value <json> --reason ...")
    const subject = req(p, "subject")
    const colon = subject.indexOf(":")
    if (colon <= 0) throw new Error("--subject must be <type>:<id> (e.g. install:inst_1 or user:user_1)")
    const subjectType = subject.slice(0, colon)
    const subjectId = subject.slice(colon + 1)
    const expiresAt = opt(p, "ttl") ? parseTtlToIso(opt(p, "ttl")!) : opt(p, "expires-at") ?? null
    const res = await client.setOverride(key, env, {
      subjectType,
      subjectId,
      value: parseJsonArg(req(p, "value"), "--value"),
      ...(opt(p, "variant") ? { variant: opt(p, "variant") } : {}),
      ...(opt(p, "payload") ? { payload: parseJsonArg(opt(p, "payload")!, "--payload") } : {}),
      reason: req(p, "reason"),
      expiresAt
    })
    out(JSON.stringify(res, null, 2))
    return 0
  }
  if (cmd === "unoverride") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags unoverride <key> --env <env> --subject type:id")
    const subject = req(p, "subject")
    const colon = subject.indexOf(":")
    if (colon <= 0) throw new Error("--subject must be <type>:<id>")
    out(JSON.stringify(await client.deleteOverride(key, env, subject.slice(0, colon), subject.slice(colon + 1)), null, 2))
    return 0
  }
  if (cmd === "simulate") {
    const traits: Record<string, unknown> = {}
    for (const pair of p.flags.trait ?? []) {
      const eq = pair.indexOf("=")
      if (eq > 0) {
        const k = pair.slice(0, eq)
        const v = pair.slice(eq + 1)
        try { traits[k] = JSON.parse(v) } catch { traits[k] = v }
      }
    }
    const ctx: Record<string, unknown> = {
      ...(opt(p, "distinct-id") ? { distinctId: opt(p, "distinct-id") } : {}),
      ...(opt(p, "install-id") ? { installId: opt(p, "install-id") } : {}),
      ...(opt(p, "device-id") ? { deviceId: opt(p, "device-id") } : {}),
      ...(opt(p, "user-id") ? { userId: opt(p, "user-id") } : {}),
      ...(opt(p, "team-id") ? { teamId: opt(p, "team-id") } : {}),
      ...(opt(p, "email") ? { email: opt(p, "email") } : {}),
      ...(opt(p, "plan-id") ? { planId: opt(p, "plan-id") } : {}),
      ...(opt(p, "channel") ? { channel: opt(p, "channel") } : {}),
      ...(opt(p, "platform") ? { platform: opt(p, "platform") } : {}),
      ...(opt(p, "app-version") ? { appVersion: opt(p, "app-version") } : {}),
      ...(opt(p, "os-version") ? { osVersion: opt(p, "os-version") } : {}),
      ...(opt(p, "country") ? { country: opt(p, "country") } : {}),
      ...(opt(p, "cohort") ? { cohort: opt(p, "cohort") } : {}),
      ...(Object.keys(traits).length ? { traits } : {})
    }
    const keys = p.flags.key
    out(JSON.stringify(await client.simulate(env, ctx, keys, opt(p, "now")), null, 2))
    return 0
  }
  if (cmd === "history") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags history <key> --env <env>")
    out(JSON.stringify(await client.history(key, env, Number(opt(p, "limit") ?? 30)), null, 2))
    return 0
  }
  if (cmd === "rollback") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags rollback <key> --env <env> --revision <n> --reason ...")
    out(JSON.stringify(await client.rollback(key, env, Number(req(p, "revision")), req(p, "reason")), null, 2))
    return 0
  }
  if (cmd === "promote") {
    const key = p.positionals[1]
    if (!key) throw new Error("usage: cmux-flags promote <key> --from <env> --to <env> --reason ...")
    const fromEnv = normalizeEnv(req(p, "from"))
    const toEnv = normalizeEnv(req(p, "to"))
    if (fromEnv === toEnv) throw new Error(`--from and --to must be different environments (both resolved to '${fromEnv}')`)
    const reason = req(p, "reason")
    const clampReason = (suffix: string) => `${reason.slice(0, Math.max(1, 512 - suffix.length))}${suffix}`
    // Each environment maps to its own PlanetScale branch (development / staging / main), so read
    // the authoritative config from `fromEnv`'s Worker and write it to `toEnv`'s Worker.
    const srcClient = new FlagsClient({ env: fromEnv, origin: opt(p, "from-origin"), token: opt(p, "token"), actor: opt(p, "actor"), actorKind: "cli", fetcher: deps.fetcher })
    const dstClient = new FlagsClient({ env: toEnv, origin: opt(p, "origin"), token: opt(p, "token"), actor: opt(p, "actor"), actorKind: "cli", fetcher: deps.fetcher })
    const detail = (await srcClient.getFlag(key)) as { flag: Record<string, unknown>; configs: Record<string, Record<string, unknown>> }
    const srcCfg = detail.configs?.[fromEnv]
    if (!srcCfg) throw new Error(`flag '${key}' has no config in ${fromEnv}`)
    try {
      await dstClient.createFlag({
        key,
        kind: detail.flag.kind,
        description: detail.flag.description,
        owner: detail.flag.owner,
        reviewBy: detail.flag.reviewBy,
        tags: detail.flag.tags,
        defaultValue: detail.flag.defaultValue,
        reason: clampReason(` (ensure flag exists for promote from ${fromEnv})`)
      })
    } catch (e) {
      if (!String(e).includes("409")) throw e
    }
    const res = await dstClient.setConfig(key, toEnv, {
      enabled: srcCfg.enabled,
      offValue: srcCfg.offValue,
      bucketingUnit: srcCfg.bucketingUnit,
      salt: srcCfg.salt,
      rules: srcCfg.rules,
      fallthrough: srcCfg.fallthrough,
      prerequisites: srcCfg.prerequisites,
      schedule: srcCfg.schedule,
      reason: clampReason(` (promoted from ${fromEnv} rev ${srcCfg.revision})`)
    })
    out(JSON.stringify(res, null, 2))
    return 0
  }
  if (cmd === "segment") {
    const sub = p.positionals[1]
    if (sub === "list") { out(JSON.stringify(await client.listSegments(), null, 2)); return 0 }
    if (sub === "set") {
      const key = p.positionals[2]
      if (!key) throw new Error("usage: cmux-flags segment set <key> --description ... --file <rules.json>")
      const rules = JSON.parse(readFileSync(req(p, "file"), "utf8")) as Record<string, unknown>
      out(JSON.stringify(await client.setSegment(key, req(p, "description"), rules), null, 2))
      return 0
    }
    if (sub === "delete") {
      const key = p.positionals[2]
      if (!key) throw new Error("usage: cmux-flags segment delete <key>")
      out(JSON.stringify(await client.deleteSegment(key), null, 2))
      return 0
    }
    throw new Error("usage: cmux-flags segment list | set | delete")
  }
  if (cmd === "seed-onboarding") {
    const results: Array<Record<string, unknown>> = []
    for (const spec of ONBOARDING_SEED_FLAGS) {
      try {
        await client.createFlag({ ...spec, reason: "seed cmux-next onboarding flag" })
        results.push({ key: spec.key, status: "created" })
      } catch (e) {
        if (String(e).includes("409")) results.push({ key: spec.key, status: "exists" })
        else throw e
      }
    }
    out(JSON.stringify({ env, results }, null, 2))
    return 0
  }
  throw new Error(`unknown command '${cmd}'`)
}

if (import.meta.main) {
  runCli(process.argv.slice(2)).then(
    (code) => process.exit(code),
    (err) => {
      console.error(`cmux-flags error: ${err instanceof Error ? err.message : String(err)}`)
      process.exit(1)
    }
  )
}
