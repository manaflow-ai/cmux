// cmux-extension-sdk/tools: define an extension's tools once, run them on the Mac and in Cloud.
//
// A tool is one op: a name, its docs, a JSON Schema for its input, a risk, and a `run` function.
// From that one definition this module derives every surface, so nothing is written twice:
//
//   - the catalog fragment cmux's daemon reads (catalog.json: CLI verb, MCP tool, palette entry,
//     code-mode function), with the same field names and rules the validator checks;
//   - the exports the Mac's app host calls (`__cmuxAppRunCommand(export, args, ...)`);
//   - the MCP tool list and a checked call, for any host that serves MCP (the Cloud service).
//
// plans/cmux-next/plugins-DESIGN.md has the model. This file is host-neutral on purpose: no
// runtime globals (the Mac adapter only looks for the app host's `CmuxError`), no `fetch`, no
// `URL`, no node modules, no JSON imports. It runs unchanged in
// QuickJS (the Mac's app host and Cloud's code-mode sandbox), Bun, Node and server JS runtimes, and a host
// can copy it as one file. Keep it that way: a host-specific need goes in the host's adapter.

/** This module's contract version. A host refuses a plugin whose `toolsApi` major is newer. */
export const TOOLS_API_VERSION = "1.0.0"

/** The JSON Schema subset tools use for input and output (the subset `checkInput` enforces). */
export interface JsonSchema {
  readonly type?: "object" | "string" | "number" | "integer" | "boolean" | "array" | "null"
  readonly description?: string
  readonly title?: string
  readonly properties?: Readonly<Record<string, JsonSchema>>
  readonly required?: ReadonlyArray<string>
  readonly additionalProperties?: boolean
  readonly items?: JsonSchema
  readonly enum?: ReadonlyArray<string | number | boolean>
  readonly minLength?: number
  readonly maxLength?: number
  readonly minimum?: number
  readonly maximum?: number
  readonly maxItems?: number
  readonly default?: unknown
}

/** The op risk classes of cmux's catalog. Only `read` is offered to agents by default. */
export type Risk = "read" | "mutate-own" | "mutate-shared" | "execute" | "send-external" | "destructive"

/** Where a tool can run. `mac`: cmux's daemon on a computer. `cloud`: the Cloud service. */
export type Host = "mac" | "cloud"

/** What a tool's `run` gets. Every host gives the same shape; `call` reaches that host's ops. */
export interface ToolContext {
  readonly host: Host
  /** The plugin id (`local/text-stats`). */
  readonly app: string
  /** Set when a person's tap, palette pick or shortcut started the run. */
  readonly gesture?: string
  /** Who asked: a person in cmux, an agent through MCP, a script. */
  readonly origin: "person" | "agent" | "script"
  /** One host op (`workspace.list`, `notification.create`), checked by the host against the plugin's grant. */
  call<T = unknown>(op: string, args?: unknown): Promise<T>
}

export interface ToolSpec<A, R> {
  /** The op's last word: lowercase letters, digits and `_` (`count`, `notify_summary`). */
  readonly name: string
  /** The palette and CLI title. A tool without `palette` is not in the palette. */
  readonly title: string
  /** One paragraph for agents and `--help` (1 to 1000 characters). */
  readonly docs: string
  readonly input: JsonSchema
  readonly output?: JsonSchema
  /** Default `read`. Anything else is a mutation: idempotency keys, approval when an agent asks. */
  readonly risk?: Risk
  /** Whether agents get it as an MCP tool. Default: `default` for `read`, `opt_in` for the rest. */
  readonly mcp?: "default" | "opt_in" | "never"
  /** A palette entry that runs the tool with `{}` (so its input must allow `{}`). */
  readonly palette?: boolean
  /** The CLI verb (`cmux <cli name> <path>`); default the name with `_` as `-`. `false`: no verb. */
  readonly cli?: { readonly path?: string; readonly positional?: ReadonlyArray<string> } | false
  /** `required`: only a person's gesture runs it; agents and scripts get `gesture.required`. */
  readonly gesture?: "required" | "optional"
  /** Hosts it can run on. Default both. A tool that calls Mac-only ops says `["mac"]`. */
  readonly hosts?: ReadonlyArray<Host>
  // Method syntax on purpose: a Tool<{ text: string }> is then a Tool<unknown> in a plugin's list.
  run(args: A, ctx: ToolContext): R | Promise<R>
}

export interface Tool<A = unknown, R = unknown> extends ToolSpec<A, R> {
  readonly risk: Risk
  readonly hosts: ReadonlyArray<Host>
}

export interface PluginSpec {
  /** `<publisher>/<name>`: `local/text-stats`, `acme/linear-tools`. */
  readonly id: string
  readonly version: string
  /** Every tool; at most 64. */
  readonly tools: ReadonlyArray<Tool>
}

export interface Plugin extends PluginSpec {
  /** The op family: the id with `/` as `.` and `-` as `_` (`local.text_stats`). */
  readonly family: string
}

/** A host-neutral error a tool throws or a call answers: the same `{code, message}` the app host sends. */
export class ToolError extends Error {
  readonly code: string
  readonly details?: unknown
  constructor(code: string, message: string, details?: unknown) {
    super(message)
    this.code = code
    this.details = details
  }
}

const TOOL_NAME = /^[a-z][a-z0-9_]{0,47}$/
const PLUGIN_ID = /^(local|[a-z0-9][a-z0-9-]{0,38})\/[a-z0-9][a-z0-9-]{0,63}$/
const CLI_PATH = /^[a-z][a-z0-9]*(-[a-z0-9]+)*( [a-z][a-z0-9]*(-[a-z0-9]+)*){0,2}$/

export function defineTool<A = Record<string, unknown>, R = unknown>(spec: ToolSpec<A, R>): Tool<A, R> {
  return { ...spec, risk: spec.risk ?? "read", hosts: spec.hosts ?? ["mac", "cloud"] }
}

export function definePlugin(spec: PluginSpec): Plugin {
  const problems = pluginProblems(spec)
  if (problems.length) throw new ToolError("plugin.invalid", problems.join("; "))
  return { ...spec, family: spec.id.replace("/", ".").replaceAll("-", "_") }
}

/** What is wrong with a plugin (empty: nothing). Pure; every host runs it before it lists a tool. */
export function pluginProblems(spec: PluginSpec): string[] {
  const out: string[] = []
  if (!PLUGIN_ID.test(spec.id)) out.push(`id "${spec.id}": <publisher>/<name>, lowercase`)
  if (spec.tools.length === 0 || spec.tools.length > 64) out.push("tools: 1 to 64")
  const seen = new Set<string>()
  for (const tool of spec.tools) {
    if (!TOOL_NAME.test(tool.name)) out.push(`tool "${tool.name}": lowercase letters, digits and _`)
    if (seen.has(tool.name)) out.push(`tool "${tool.name}" twice`)
    seen.add(tool.name)
    if (tool.docs.length < 1 || tool.docs.length > 1000) out.push(`tool "${tool.name}": docs 1 to 1000 characters`)
    if (tool.input.type !== "object") out.push(`tool "${tool.name}": input must be an object schema`)
    if (tool.palette && (tool.input.required?.length ?? 0) > 0)
      out.push(`tool "${tool.name}": a palette tool runs with {}, so it cannot require input`)
    const path = cliPath(tool)
    if (path !== null && !CLI_PATH.test(path)) out.push(`tool "${tool.name}": cli path "${path}"`)
    if (tool.risk === "destructive" && tool.mcp === "default")
      out.push(`tool "${tool.name}": a destructive tool is never offered to agents by default`)
  }
  return out
}

/** The op's full name (`local.text_stats.count`). */
export const opName = (plugin: Plugin, tool: Tool): string => `${plugin.family}.${tool.name}`

/** The MCP tool name of an op: `.` and `-` as `_` (the daemon's `cmux_app_manifest::mcp_tool_name`). */
export const mcpToolName = (op: string): string => op.replace(/[.-]/g, "_")

/** The export the Mac's app host calls for a tool. */
export const exportName = (tool: Tool): string => `tool_${tool.name}`

const mcpExpose = (tool: Tool) => tool.mcp ?? (tool.risk === "read" ? "default" : "opt_in")
const cliPath = (tool: Tool): string | null => (tool.cli === false ? null : (tool.cli?.path ?? tool.name.replaceAll("_", "-")))

/** The catalog fragment (`catalog: "catalog.json"` in cmux-app.json), as the daemon's validator reads it. */
export function catalogFragment(plugin: Plugin, since = `${plugin.family}/1`) {
  const owner = `app:${plugin.id}`
  return {
    schema_version: 1,
    family: plugin.family,
    owner,
    operations: plugin.tools
      .filter((tool) => tool.hosts.includes("mac"))
      .map((tool) => {
        const read = tool.risk === "read"
        const path = cliPath(tool)
        return {
          name: opName(plugin, tool),
          owner,
          class: read ? "read" : "mutation",
          risk: tool.risk,
          idempotency: read ? "forbidden" : "required",
          input: tool.input,
          ...(tool.output ? { output: tool.output } : {}),
          cli: path === null ? null : { path, ...(tool.cli && tool.cli.positional ? { positional: [...tool.cli.positional] } : {}), visible: true },
          mcp: { expose: mcpExpose(tool) },
          ...(tool.palette ? { palette: { title: tool.title } } : {}),
          ...(tool.gesture ? { gesture: tool.gesture } : {}),
          docs: tool.docs,
          since,
          export: exportName(tool),
        }
      }),
  }
}

/** The runtime's command context on the Mac (`__cmuxAppRunCommand`). */
interface MacCommandContext {
  readonly app: string
  readonly gesture?: string
  readonly cmux: { call<T = unknown>(name: string, params?: unknown): Promise<T> }
}

/**
 * The exports the Mac's app host calls: `export const { tool_count } = macExports(plugin)` in the
 * extension's main script. Each checks its input, then runs the tool with a Mac context.
 */
export function macExports(plugin: Plugin): Record<string, (args: unknown, ctx: MacCommandContext) => Promise<unknown>> {
  const out: Record<string, (args: unknown, ctx: MacCommandContext) => Promise<unknown>> = {}
  for (const tool of plugin.tools) {
    if (!tool.hosts.includes("mac")) continue
    out[exportName(tool)] = (args, ctx) =>
      runChecked(tool, args, {
        host: "mac",
        app: ctx.app,
        ...(ctx.gesture ? { gesture: ctx.gesture } : {}),
        origin: ctx.gesture ? "person" : "agent",
        call: (op, a) => ctx.cmux.call(op, a),
      }).catch((error: unknown) => {
        throw macError(error)
      })
  }
  return out
}

/**
 * The runtime answers a command's error with its code only when it is the runtime's own `CmuxError`
 * (a global in the app host); anything else becomes `command.failed`. So a `ToolError` leaves as one.
 */
function macError(error: unknown): unknown {
  const CmuxError = (globalThis as { CmuxError?: new (code: string, message: string, details?: unknown) => Error }).CmuxError
  return error instanceof ToolError && CmuxError ? new CmuxError(error.code, error.message, error.details) : error
}

export interface McpToolDefinition {
  readonly name: string
  readonly description: string
  readonly inputSchema: JsonSchema
  readonly annotations: { readonly readOnlyHint: boolean; readonly destructiveHint: boolean }
}

/** The MCP tools a host offers agents for `host`: `default` tools only, as the daemon lists them. */
export function mcpTools(plugin: Plugin, host: Host): McpToolDefinition[] {
  return plugin.tools
    .filter((tool) => tool.hosts.includes(host) && mcpExpose(tool) === "default")
    .map((tool) => ({
      name: mcpToolName(opName(plugin, tool)),
      description: `${tool.title} (${plugin.id}): ${tool.docs}`,
      inputSchema: tool.input,
      annotations: { readOnlyHint: tool.risk === "read", destructiveHint: tool.risk === "destructive" },
    }))
}

/** Runs the MCP tool `name` for an agent: refuses a tool not offered on this host, checks input, runs. */
export async function callMcpTool(plugin: Plugin, name: string, args: unknown, ctx: Omit<ToolContext, "app">): Promise<unknown> {
  const tool = plugin.tools.find((t) => mcpToolName(opName(plugin, t)) === name)
  if (!tool || !tool.hosts.includes(ctx.host) || mcpExpose(tool) !== "default")
    throw new ToolError("apps.op.not_offered", `${plugin.id} does not offer ${name} to agents on ${ctx.host}`)
  if (tool.gesture === "required" && !ctx.gesture) throw new ToolError("gesture.required", `${name} runs only from a person's gesture`)
  return runChecked(tool, args, { ...ctx, app: plugin.id })
}

async function runChecked(tool: Tool, args: unknown, ctx: ToolContext): Promise<unknown> {
  const value = args ?? {}
  const problems = checkInput(tool.input, value)
  if (problems.length) throw new ToolError("input.invalid", problems.join("; "), { problems })
  return tool.run(value, ctx)
}

/** Checks `value` against the schema subset above. Returns one line per problem (empty: valid). */
export function checkInput(schema: JsonSchema, value: unknown, path = "input"): string[] {
  const out: string[] = []
  const type = schema.type
  const actual = value === null ? "null" : Array.isArray(value) ? "array" : typeof value
  if (type === "integer") {
    if (typeof value !== "number" || !Number.isInteger(value)) return [`${path}: an integer`]
  } else if (type !== undefined && type !== actual) {
    return [`${path}: ${type === "object" ? "an object" : `a ${type}`}, not ${actual}`]
  }
  if (schema.enum && !schema.enum.includes(value as string | number | boolean)) out.push(`${path}: one of ${schema.enum.join(", ")}`)
  if (typeof value === "string") {
    const length = [...value].length
    if (schema.minLength !== undefined && length < schema.minLength) out.push(`${path}: at least ${schema.minLength} characters`)
    if (schema.maxLength !== undefined && length > schema.maxLength) out.push(`${path}: at most ${schema.maxLength} characters`)
  }
  if (typeof value === "number") {
    if (schema.minimum !== undefined && value < schema.minimum) out.push(`${path}: at least ${schema.minimum}`)
    if (schema.maximum !== undefined && value > schema.maximum) out.push(`${path}: at most ${schema.maximum}`)
  }
  if (Array.isArray(value)) {
    if (schema.maxItems !== undefined && value.length > schema.maxItems) out.push(`${path}: at most ${schema.maxItems} items`)
    if (schema.items) value.forEach((item, i) => out.push(...checkInput(schema.items as JsonSchema, item, `${path}[${i}]`)))
  }
  if (actual === "object" && value !== null) {
    const record = value as Record<string, unknown>
    // Own keys only: `constructor` or `toString` is not a property a schema declared, nor a present input.
    for (const key of schema.required ?? []) if (!hasOwn(record, key)) out.push(`${path}.${key}: required`)
    for (const [key, item] of Object.entries(record)) {
      const sub = schema.properties && hasOwn(schema.properties, key) ? schema.properties[key] : undefined
      if (sub) out.push(...checkInput(sub, item, `${path}.${key}`))
      else if (schema.additionalProperties === false) out.push(`${path}.${key}: not allowed`)
    }
  }
  return out
}

const hasOwn = (record: object, key: string): boolean => Object.prototype.hasOwnProperty.call(record, key)
