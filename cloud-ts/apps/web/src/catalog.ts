import { type AgentKind, type Effort, type MachineSize, type PermissionMode, SIZES } from "@cloud-ts/protocol";

// What the new-thread pickers offer, and the person's saved defaults. The model lists are the
// harnesses' own aliases; a server catalog (api/models.ts) replaces them when the model-route
// workstream serves one, and any other model id can be typed in.

export type Choice<T extends string = string> = { value: T; label: string; hint?: string };

export const HARNESSES: Choice<AgentKind>[] = [
  { value: "claude", label: "Claude Code" },
  { value: "codex", label: "Codex" },
  { value: "echo", label: "Echo", hint: "Test agent: answers with your words" },
];

const DEFAULT_ONLY: Choice[] = [{ value: "", label: "Default" }];

/** The static list for a harness; the others (the registry has ten) offer their own once a machine reports them. */
export const modelsOf = (agent: AgentKind): Choice[] => MODELS[agent] ?? DEFAULT_ONLY;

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
    return { ...FACTORY_DEFAULTS, ...(JSON.parse(localStorage.getItem(KEY) ?? "{}") as Partial<Defaults>) };
  } catch {
    return FACTORY_DEFAULTS;
  }
}

export function saveDefaults(d: Defaults) {
  try {
    localStorage.setItem(KEY, JSON.stringify(d));
  } catch {}
}

/** "owner/name", "owner/name#ref" or a GitHub URL. */
export function parseRepo(s: string): { owner: string; name: string; ref?: string } | null {
  const m = /^(?:https?:\/\/github\.com\/|git@github\.com:)?([\w.-]+)\/([\w.-]+?)(?:\.git)?(?:[#@]([\w./-]+))?\/?$/.exec(s.trim());
  return m ? { owner: m[1]!, name: m[2]!, ...(m[3] ? { ref: m[3] } : {}) } : null;
}
