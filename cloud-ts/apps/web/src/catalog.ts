import { type AgentKind, CANONICAL_MODES, type Effort, type HarnessInfo, type MachineSize, type PermissionMode, type SessionOptions, SIZES } from "@cloud-ts/protocol";
import { HOSTED } from "./mode.ts";
import { localKv } from "./scope.ts";

// What the new-thread pickers offer, and the person's saved defaults. The lists come from
// GET /v1/harnesses (api/harnesses.ts) when the server answers and the harness has reported
// its pickers (`HarnessInfo.options`, known once a machine has started it); the static lists
// below are what is shown until then, and when the route is missing. Any other model id can
// be typed in.

export type Choice<T extends string = string> = { value: T; label: string; hint?: string; off?: boolean };

export const HARNESSES: Choice<AgentKind>[] = [
  { value: "claude", label: "Claude Code" },
  { value: "codex", label: "Codex" },
  ...(HOSTED ? [] : [{ value: "echo" as const, label: "Echo", hint: "Test agent: answers with your words" }]),
];

const DEFAULT_ONLY: Choice[] = [{ value: "", label: "Default" }];

/** The static list for a harness; the others (the registry has ten) offer their own once a machine reports them. */
export const modelsOf = (agent: AgentKind): Choice[] => MODELS[agent] ?? DEFAULT_ONLY;

// ---------- the same pickers from what machines report ----------

/**
 * The harness picker: the ones a machine can run, by the server's names. The built-in list
 * when the server reported none (no route, or no machine connected yet). `keep` stays in the
 * list whatever the server says, so a saved default is never silently swapped.
 */
export function harnessChoices(list: HarnessInfo[] | undefined, keep?: AgentKind): Choice<AgentKind>[] {
  const hint = (id: string) => HARNESSES.find((h) => h.value === id)?.hint;
  const out: Choice<AgentKind>[] = (list ?? []).filter((h) => h.available).map((h) => ({ value: h.id as AgentKind, label: h.name || h.id, hint: hint(h.id) }));
  if (!out.length) out.push(...HARNESSES);
  if (keep && !out.some((c) => c.value === keep)) {
    const known = list?.find((h) => h.id === keep);
    out.push({ value: keep, label: known ? `${known.name || keep} (not installed)` : labelOf(HARNESSES, keep), hint: known?.error ?? hint(keep) });
  }
  return out;
}

/** A harness's name as the server reports it, else the built-in one, else its id. */
export const harnessName = (list: HarnessInfo[] | undefined, id: string): string => list?.find((h) => h.id === id)?.name || HARNESS_NAMES[id] || id;

/** Names for lists that have no server answer at hand (thread rows, usage). The server's list (GET /v1/harnesses) wins where there is one. */
const HARNESS_NAMES: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  gemini: "Gemini CLI",
  opencode: "OpenCode",
  pi: "Pi",
  cursor: "Cursor",
  antigravity: "Antigravity",
  hermes: "Hermes Agent",
  openclaw: "OpenClaw",
  muse: "Muse Code",
  echo: "Echo",
};

const withDefault = (current: string | null | undefined, list: { id: string; name: string; description?: string }[]): Choice[] => [
  { value: "", label: list.find((c) => c.id === current) ? `Default (${list.find((c) => c.id === current)!.name})` : "Default" },
  ...list.map((c) => ({ value: c.id, label: c.name || c.id, hint: c.description })),
];

/** A harness's models as it reported them (a missing list: it has no model picker), else the static list. */
export const modelChoices = (agent: AgentKind, o: SessionOptions | undefined): Choice[] => (o ? withDefault(o.model, o.models ?? []) : modelsOf(agent));

export const effortChoices = (o: SessionOptions | undefined): Choice<Effort | "">[] => (o ? withDefault(o.effort, o.efforts ?? []) : EFFORTS);

/**
 * The composer's four modes, limited to the ones the harness maps to a mode of its own
 * (`modeAliases`), then the harness's other modes under their own ids.
 */
export function modeChoices(o: SessionOptions | undefined): Choice<PermissionMode>[] {
  if (!o) return MODES;
  const aliases = o.modeAliases ?? {};
  const canonical = MODES.filter((m) => m.value === "default" || m.value in aliases);
  const taken = new Set<string>([...Object.values(aliases), ...CANONICAL_MODES]);
  return [...canonical, ...(o.modes ?? []).filter((m) => !taken.has(m.id)).map((m) => ({ value: m.id, label: m.name || m.id, hint: m.description }))];
}

/** The value itself when the list has it, else the list's first (a choice the new harness does not offer falls back to its default). */
export const valid = <T extends string>(choices: Choice<T>[], value: T): T => (choices.some((c) => c.value === value) ? value : choices[0]!.value);

export const MODELS: Partial<Record<AgentKind, Choice[]>> = {
  claude: [
    { value: "", label: "Default" },
    { value: "opus", label: "Opus" },
    { value: "sonnet", label: "Sonnet" },
    { value: "haiku", label: "Haiku" },
  ],
  codex: DEFAULT_ONLY,
  echo: DEFAULT_ONLY,
};

export const EFFORTS: Choice<Effort | "">[] = [
  { value: "", label: "Default" },
  { value: "low", label: "Low" },
  { value: "medium", label: "Medium" },
  { value: "high", label: "High" },
  { value: "xhigh", label: "Extra high" },
  { value: "max", label: "Max" },
];

export const MODES: Choice<PermissionMode>[] = [
  { value: "default", label: "Ask first", hint: "Asks before edits and commands" },
  { value: "acceptEdits", label: "Accept edits", hint: "Edits files without asking" },
  { value: "plan", label: "Plan", hint: "Plans without changing anything" },
  { value: "bypassPermissions", label: "Full access", hint: "Never asks" },
];

export const SIZE_CHOICES: Choice<MachineSize>[] = (Object.keys(SIZES) as MachineSize[]).map((s) => ({
  value: s,
  label: s.toUpperCase(),
  hint: `${SIZES[s].vcpu} vCPU · ${SIZES[s].memGiB} GB memory · ${SIZES[s].diskGiB} GB disk`,
}));

export const labelOf = (choices: Choice[], value: string | null | undefined) => choices.find((c) => c.value === (value ?? ""))?.label ?? value ?? "";

export type Defaults = {
  agent: AgentKind;
  model: string;
  effort: Effort | "";
  mode: PermissionMode;
  size: MachineSize;
  environmentId: string;
  enterSends: boolean;
};

export const FACTORY_DEFAULTS: Defaults = { agent: "claude", model: "", effort: "", mode: "default", size: "sm", environmentId: "", enterSends: true };

const KEY = "cloud-ts.defaults";

export function loadDefaults(): Defaults {
  try {
    return { ...FACTORY_DEFAULTS, ...(JSON.parse(localKv.getItem(KEY) ?? "{}") as Partial<Defaults>) };
  } catch {
    return FACTORY_DEFAULTS;
  }
}

export function saveDefaults(d: Defaults) {
  try {
    localKv.setItem(KEY, JSON.stringify(d));
  } catch {}
}

/** "owner/name", "owner/name#ref" or a GitHub URL. */
export function parseRepo(s: string): { owner: string; name: string; ref?: string } | null {
  const m = /^(?:https?:\/\/github\.com\/|git@github\.com:)?([\w.-]+)\/([\w.-]+?)(?:\.git)?(?:[#@]([\w./-]+))?\/?$/.exec(s.trim());
  return m ? { owner: m[1]!, name: m[2]!, ...(m[3] ? { ref: m[3] } : {}) } : null;
}
