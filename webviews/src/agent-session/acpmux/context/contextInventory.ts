// A chat's effective prompt context as acpmux reports it (`_acpmux/context`, acpmux
// context_inventory.rs), read for the Context screen (ContextScreen.tsx). acpmux returns the text
// only of what cmux adds (and of a verified local preset prompt); the harness's own prompt, its memory
// files, MCP tools and skills come as token counts the harness measured. Everything here is parsed
// defensively: a field of the wrong type is dropped, never thrown on.

/// One part of the context. `text` is set only for text cmux owns.
export type InventoryPart = {
  id: string;
  source: string;
  label: string;
  tokens: number;
  included: boolean;
  editable: boolean;
  /// `measured` (the harness counted it), `estimated` (cmux did), `unavailable` (not reported).
  measurement: "measured" | "estimated" | "unavailable";
  channel?: string;
  text?: string;
};

/// A preset prompt acpmux lets this chat's folder override (`overrides.parts`).
export type PromptOverride = { label: string; defaultText: string; user?: string; project?: string };

export type Inventory = {
  parts: InventoryPart[];
  /// The harness's total when it reported one, else cmux's own estimate.
  totalTokens: number;
  providerTotalTokens?: number;
  cmuxTokens: number;
  maxTokens?: number;
  /// False over a remote connection, which gets counts only.
  canEdit: boolean;
  /// cmux's default first-turn guidance (agent_tools.rs CONCURRENT_WORK_RULE) and the saved
  /// replacements: `user` for every chat, `project` for chats in `cwd`. `undefined` is none saved;
  /// an empty string turns the guidance off.
  defaultText?: string;
  user?: string;
  project?: string;
  cwd: string;
  prompts: Record<string, PromptOverride>;
};

/// The groups the screen lists, in order.
export type GroupId = "cmux" | "harness" | "memory" | "mcp" | "skill";
export const GROUPS: readonly GroupId[] = ["cmux", "harness", "memory", "mcp", "skill"];

const record = (value: unknown): Record<string, unknown> | undefined =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
const text = (value: unknown) => (typeof value === "string" ? value : undefined);
const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? Math.max(0, value) : 0);
const optionalCount = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) ? Math.max(0, value) : undefined;
const MEASUREMENTS = new Set(["measured", "estimated", "unavailable"]);

function part(value: unknown): InventoryPart | undefined {
  const row = record(value);
  const id = text(row?.id);
  if (!row || !id) return undefined;
  const measurement = text(row.measurement);
  const out: InventoryPart = {
    id,
    source: text(row.source) ?? "",
    label: text(row.label) || id,
    tokens: count(row.tokens),
    included: row.included !== false,
    editable: row.editable === true,
    measurement:
      measurement && MEASUREMENTS.has(measurement) ? (measurement as InventoryPart["measurement"]) : "measured",
  };
  const channel = text(row.channel);
  if (channel) out.channel = channel;
  const body = text(row.text);
  if (body !== undefined) out.text = body;
  return out;
}

/// The inventory in `value`, or none when it is not one.
export function parseInventory(value: unknown): Inventory | undefined {
  const root = record(value);
  if (!root || !Array.isArray(root.parts)) return undefined;
  const overrides = record(root.overrides);
  const prompts: Record<string, PromptOverride> = {};
  const rawParts = overrides ? record(overrides.parts) : undefined;
  if (rawParts) {
    for (const id in rawParts) {
      if (!Object.prototype.hasOwnProperty.call(rawParts, id)) continue;
      const prompt = record(rawParts[id]);
      const defaultText = text(prompt?.defaultText);
      if (!prompt || defaultText === undefined) continue;
      const entry: PromptOverride = {
        label: text(prompt.label) || id,
        defaultText,
      };
      const user = text(prompt.user);
      if (user !== undefined) entry.user = user;
      const project = text(prompt.project);
      if (project !== undefined) entry.project = project;
      prompts[id] = entry;
    }
  }
  const parts: InventoryPart[] = [];
  for (let i = 0; i < root.parts.length; i += 1) {
    const parsedPart = part(root.parts[i]);
    if (parsedPart !== undefined) parts.push(parsedPart);
  }
  const inv: Inventory = {
    parts,
    totalTokens: count(root.totalTokens),
    cmuxTokens: count(root.cmuxTokens),
    canEdit: root.canEditOverrides === true,
    cwd: text(overrides?.cwd) ?? "",
    prompts,
  };
  const providerTotalTokens = optionalCount(root.providerTotalTokens);
  if (providerTotalTokens !== undefined) inv.providerTotalTokens = providerTotalTokens;
  const maxTokens = optionalCount(root.maxTokens);
  if (maxTokens !== undefined) inv.maxTokens = maxTokens;
  if (overrides) {
    const defaultText = text(overrides.defaultText);
    if (defaultText !== undefined) inv.defaultText = defaultText;
    const user = text(overrides.user);
    if (user !== undefined) inv.user = user;
    const project = text(overrides.project);
    if (project !== undefined) inv.project = project;
  }
  return inv;
}

/// The group a part is listed under: everything cmux adds (its guidance, MCP instructions, a moved
/// folder's instructions, a preset prompt), then the harness's own categories and its detail lists.
export function groupOf(part: InventoryPart): GroupId {
  if (part.source.startsWith("cmux-")) return "cmux";
  if (part.source === "memory") return "memory";
  if (part.source === "mcp") return "mcp";
  if (part.source === "skill") return "skill";
  return "harness";
}

/// The parts of each group that have something to show, in the order acpmux sent them. A cmux part
/// with no text and no tokens (a server acpmux names but cannot measure) is still listed: it says
/// what the chat was given.
export function grouped(inventory: Inventory): { id: GroupId; parts: InventoryPart[] }[] {
  const buckets: Record<GroupId, InventoryPart[] | undefined> = {
    cmux: undefined,
    harness: undefined,
    memory: undefined,
    mcp: undefined,
    skill: undefined,
  };
  for (let i = 0; i < inventory.parts.length; i += 1) {
    const p = inventory.parts[i]!;
    const id = groupOf(p);
    let list = buckets[id];
    if (!list) buckets[id] = list = [];
    list.push(p);
  }
  const out: { id: GroupId; parts: InventoryPart[] }[] = [];
  for (let i = 0; i < GROUPS.length; i += 1) {
    const id = GROUPS[i]!;
    const parts = buckets[id];
    if (parts) out.push({ id, parts });
  }
  return out;
}

/// What the guidance editor starts from in `scope`: that scope's saved text, else what a new chat
/// there gets today (a folder's chat falls back to the text for every chat, then to cmux's default).
export function guidanceDraft(inventory: Inventory, scope: "user" | "project"): string {
  if (scope === "project" && inventory.project !== undefined) return inventory.project;
  return inventory.user ?? inventory.defaultText ?? "";
}
