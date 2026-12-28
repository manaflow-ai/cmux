import type { Choice, ConfigOption, SessionOptions } from "@cloud-ts/protocol";
import { CANONICAL_MODES, isModelSetting, MODEL_FIELD_REQUIRED } from "@cloud-ts/protocol";
import type { Json } from "./map.ts";
import type { Harness, ModeTargetAlias } from "./registry.ts";

// Pickers. A harness reports its settings in three ACP shapes, depending on the adapter:
//   - `configOptions` (claude-agent-acp, codex-acp, opencode): selects with a category
//     ("model", "thought_level", "mode", …), changed with session/set_config_option;
//   - `modes` (session/set_mode) and `models` (session/set_model) on older adapters.
// This file reads all three into one SessionOptions and turns "set model/effort/mode" into the
// calls that harness needs.

/** What a session/new, session/load or session/resume result says about settings; kept current from updates. */
export type AcpState = {
  configOptions?: Json[];
  modes?: { currentModeId?: string; availableModes?: Json[] };
  models?: { currentModelId?: string; availableModels?: Json[] };
  /** Whether this session has ever offered efforts: a model can take them away (applyWant). Not the agent's. */
  hadEfforts?: boolean;
};

export function stateFrom(result: Json | undefined): AcpState {
  const st: AcpState = {};
  if (Array.isArray(result?.configOptions)) st.configOptions = result.configOptions as Json[];
  if (result?.modes && typeof result.modes === "object") st.modes = result.modes as AcpState["modes"];
  if (result?.models && typeof result.models === "object") st.models = result.models as AcpState["models"];
  return st;
}

const choice = (id: unknown, name: unknown, description: unknown): Choice => {
  const c: Choice = { id: String(id), name: String(name ?? id) };
  if (typeof description === "string" && description) c.description = description;
  return c;
};

/** A select's options; ACP allows them grouped (`{ group, name, options }`). */
function flatten(options: unknown): Choice[] {
  if (!Array.isArray(options)) return [];
  const out: Choice[] = [];
  for (const o of options as Json[]) {
    if (Array.isArray(o.options)) out.push(...flatten(o.options));
    else out.push(choice(o.value, o.name, o.description));
  }
  return out;
}

export function configOptions(st: AcpState): ConfigOption[] {
  return (st.configOptions ?? []).map((o) => {
    const c: ConfigOption = {
      id: String(o.id),
      name: String(o.name ?? o.id),
      current: String(o.currentValue ?? ""),
      // A boolean option is a two-choice select to the composer.
      choices: o.type === "boolean" ? [choice("true", "On", undefined), choice("false", "Off", undefined)] : flatten(o.options),
    };
    if (typeof o.description === "string") c.description = o.description;
    if (typeof o.category === "string") c.category = o.category;
    return c;
  });
}

const byCategory = (cfg: ConfigOption[], category: string) => cfg.find((c) => c.category === category);

/** Codex's older adapter folds effort into the model id: "gpt-5[high]". */
const BRACKET = /^(.*)\[([^\]]+)\]$/;

/** The pickers of a session, from its ACP state. */
export function toOptions(st: AcpState, harness: Harness): SessionOptions {
  const cfg = configOptions(st);
  const out: SessionOptions = {};
  const model = byCategory(cfg, "model");
  const effort = byCategory(cfg, "thought_level");
  const mode = byCategory(cfg, "mode");

  if (model) {
    out.model = model.current || null;
    out.models = model.choices;
  } else if (st.models?.availableModels) {
    const all = st.models.availableModels.map((m) => choice(m.modelId, m.name, m.description));
    const cur = st.models.currentModelId ?? null;
    if (!effort && all.length && all.every((m) => BRACKET.test(m.id))) {
      // Split "model[effort]" ids into a model picker and an effort picker.
      const models = new Map<string, Choice>();
      const efforts = new Map<string, Choice>();
      for (const m of all) {
        const [, base, eff] = BRACKET.exec(m.id)!;
        if (!models.has(base!)) models.set(base!, { id: base!, name: m.name.replace(/\s*\([^)]*\)\s*$/, "") });
        if (!efforts.has(eff!)) efforts.set(eff!, { id: eff!, name: eff! });
      }
      const m = cur ? BRACKET.exec(cur) : null;
      out.model = m ? m[1]! : cur;
      out.models = [...models.values()];
      out.effort = m ? m[2]! : null;
      out.efforts = [...efforts.values()];
    } else {
      out.model = cur;
      out.models = all;
    }
  }
  if (effort) {
    out.effort = effort.current || null;
    out.efforts = effort.choices;
  }
  if (mode) {
    out.mode = mode.current || null;
    out.modes = mode.choices;
  } else if (st.modes?.availableModes) {
    out.mode = st.modes.currentModeId ?? null;
    out.modes = st.modes.availableModes.map((m) => choice(m.id, m.name, m.description));
  }

  // Which composer modes this harness has, and which one is in effect.
  const aliases: Record<string, string> = {};
  let byConfig: string | null = null; // a config-backed mode that is switched on (Codex plan) wins
  let byMode: string | null = null;
  for (const canon of CANONICAL_MODES) {
    const r = resolveMode(canon, out, cfg, harness);
    if (!r) continue;
    aliases[canon] = r.config ? `${r.config}=${r.value}` : r.mode!;
    if (r.config) {
      if (cfg.find((c) => c.id === r.config)?.current === r.value) byConfig ??= canon;
    } else if (out.mode === r.mode) byMode ??= canon;
  }
  if (Object.keys(aliases).length) out.modeAliases = aliases;
  if (out.modes) out.permissionMode = byConfig ?? byMode;
  if (cfg.length) out.config = cfg;
  return out;
}

function configAliases(harness: Harness): { config: string; value: string }[] {
  return Object.values(harness.modeAliases ?? {})
    .flatMap((a) => (Array.isArray(a) ? a : [a]))
    .filter((a): a is Exclude<ModeTargetAlias, string> => typeof a !== "string");
}

type ModeTarget = { mode?: string; config?: string; value?: string };

/** What a wanted mode (a composer mode or the harness's own id) means for this harness, or null when it has none. */
export function resolveMode(want: string, opts: SessionOptions, cfg: ConfigOption[], harness: Harness): ModeTarget | null {
  const modes = opts.modes ?? [];
  const aliases = harness.modeAliases?.[want];
  for (const alias of aliases === undefined ? [] : Array.isArray(aliases) ? aliases : [aliases]) {
    if (typeof alias !== "string") {
      const c = cfg.find((x) => x.id === alias.config);
      if (c?.choices.some((x) => x.id === alias.value)) return { config: alias.config, value: alias.value };
    } else if (modes.some((m) => m.id === alias)) return { mode: alias };
  }
  const direct = pick(modes, want);
  return direct ? { mode: direct.id } : null;
}

/**
 * The choice a wanted value names: its id, then id or name ignoring case, then the one choice
 * whose id is a word of the wanted value ("claude-haiku-5-5" picks "haiku").
 */
export function pick(choices: Choice[], want: string): Choice | undefined {
  const exact = choices.find((c) => c.id === want);
  if (exact) return exact;
  const w = want.toLowerCase();
  const ci = choices.find((c) => c.id.toLowerCase() === w || c.name.toLowerCase() === w);
  if (ci) return ci;
  const words = w.split(/[^a-z0-9.]+/).filter(Boolean);
  const hits = choices.filter((c) => c.id.length > 2 && words.includes(c.id.toLowerCase()));
  return hits.length === 1 ? hits[0] : undefined;
}

export type Want = { model?: string; effort?: string; mode?: string; config?: Record<string, string> };

/** The agent calls a session's settings are changed through. */
export type Setter = {
  request<T = Json>(method: string, params: Json): Promise<T>;
  sessionId: string;
};

const names = (c: Choice[]) => c.map((x) => x.id).join(", ");

/**
 * Applies wanted settings to a session, in the order model, effort, mode, others (a model
 * change can change the efforts on offer). Keeps `st` current from the answers. Returns one
 * message per setting that could not be applied; it never applies a different value instead.
 */
export async function applyWant(set: Setter, st: AcpState, harness: Harness, want: Want): Promise<string[]> {
  // The controller may not know this adapter's option ids yet. Check the entire patch
  // before changing even the first setting, then recheck if the adapter changes its list.
  const extras = Object.entries(want.config ?? {});
  if (extras.length) {
    const options = configOptions(st);
    if (extras.some(([id]) => isModelSetting(id, options))) return [MODEL_FIELD_REQUIRED];
  }
  const errors: string[] = [];
  const setConfig = async (configId: string, value: string) => {
    const opt = (st.configOptions ?? []).find((o) => o.id === configId);
    const params: Json = { sessionId: set.sessionId, configId, value };
    if (opt?.type === "boolean") {
      params.type = "boolean";
      params.value = value === "true" || value === "on";
    }
    const r = await set.request<Json>("session/set_config_option", params);
    if (Array.isArray(r?.configOptions)) st.configOptions = r.configOptions as Json[];
    else if (opt) opt.currentValue = params.value;
  };
  const attempt = async (what: string, f: () => Promise<void>) => {
    try {
      await f();
    } catch (e) {
      errors.push(`${harness.name}: could not set ${what}: ${(e as Error).message}`);
    }
  };
  // Whether the session has offered efforts: a model change can take them away, in this call or an earlier one (a
  // client may send the model with the start and the effort after it).
  if (toOptions(st, harness).efforts) st.hadEfforts = true;

  if (want.model !== undefined) {
    await attempt(`model ${want.model}`, async () => {
      const o = toOptions(st, harness);
      const cfg = byCategory(configOptions(st), "model");
      const hit = pick(o.models ?? [], want.model!);
      if (cfg) {
        // Not in the list: the adapter may still know the id (a full model id for an alias).
        try {
          await setConfig(cfg.id, hit?.id ?? want.model!);
        } catch (e) {
          throw hit ? e : new Error(`not one of ${names(o.models ?? [])}`);
        }
      } else if (st.models) {
        const bracketed = (st.models.availableModels ?? []).some((m) => BRACKET.test(String(m.modelId)));
        const base = hit?.id ?? want.model!;
        const modelId = bracketed ? `${base}[${want.effort ?? o.effort ?? "medium"}]` : base;
        if (!hit && bracketed) throw new Error(`not one of ${names(o.models ?? [])}`);
        await set.request("session/set_model", { sessionId: set.sessionId, modelId });
        st.models.currentModelId = modelId;
      } else throw new Error("this harness has no model picker");
    });
  }

  if (want.effort !== undefined) {
    await attempt(`effort ${want.effort}`, async () => {
      const o = toOptions(st, harness);
      const cfg = byCategory(configOptions(st), "thought_level");
      const hit = pick(o.efforts ?? [], want.effort!);
      // The session's model has no effort levels (one of a plan's included models on Claude Code) where another of
      // its models had: the effort a client sends with every start has nothing to apply to, and the chat runs. A
      // harness that never had efforts still says so, and a value the model does not offer is still refused: nothing
      // else is set instead.
      // A session that never showed efforts either (one resumed on such a model in a new process) is the same case
      // for a harness whose efforts are its model's.
      if (!o.efforts && (st.hadEfforts || harness.effortsByModel)) return;
      if (!o.efforts) throw new Error("this harness has no effort picker");
      if (!hit) throw new Error(`not one of ${names(o.efforts)}`);
      if (cfg) return setConfig(cfg.id, hit.id);
      const modelId = `${o.model}[${hit.id}]`; // effort folded into the model id
      await set.request("session/set_model", { sessionId: set.sessionId, modelId });
      st.models!.currentModelId = modelId;
    });
  }

  if (want.mode !== undefined) {
    await attempt(`mode ${want.mode}`, async () => {
      const o = toOptions(st, harness);
      const cfgs = configOptions(st);
      const target = resolveMode(want.mode!, o, cfgs, harness);
      // "default" on a harness with no modes at all is what it already does: a client's picker default must not fail the thread.
      if (!target && !o.modes && want.mode === "default") return;
      if (!target) throw new Error(o.modes ? `not one of ${names(o.modes)}` : "this harness has no modes");
      // Leaving a config-backed mode (Codex plan): switch that setting back first.
      for (const a of configAliases(harness)) {
        const c = cfgs.find((x) => x.id === a.config);
        if (!c || c.current !== a.value || (target.config === a.config && target.value === a.value)) continue;
        const back = c.choices.find((x) => x.id === "default") ?? c.choices.find((x) => x.id !== a.value);
        if (back) await setConfig(a.config, back.id);
      }
      if (target.config) return setConfig(target.config, target.value!);
      const cfg = byCategory(cfgs, "mode");
      if (cfg) return setConfig(cfg.id, target.mode!);
      await set.request("session/set_mode", { sessionId: set.sessionId, modeId: target.mode! });
      if (st.modes) st.modes.currentModeId = target.mode!;
    });
  }

  for (const [id, value] of extras) {
    await attempt(`${id} to ${value}`, async () => {
      const options = configOptions(st);
      if (isModelSetting(id, options)) throw new Error(MODEL_FIELD_REQUIRED);
      const c = options.find((x) => x.id === id);
      if (!c) throw new Error("this harness has no such setting");
      const hit = pick(c.choices, value);
      if (!hit) throw new Error(`not one of ${names(c.choices)}`);
      await setConfig(id, hit.id);
    });
  }
  return errors;
}

/** Applies an ACP `current_mode_update` / `config_option_update` to the state. */
export function applyUpdate(st: AcpState, u: Json): boolean {
  if (u.sessionUpdate === "current_mode_update" && typeof u.currentModeId === "string") {
    st.modes = { ...(st.modes ?? {}), currentModeId: u.currentModeId };
    const mode = (st.configOptions ?? []).find((o) => o.category === "mode");
    if (mode) mode.currentValue = u.currentModeId;
    return true;
  }
  if (u.sessionUpdate === "config_option_update" && Array.isArray(u.configOptions)) {
    st.configOptions = u.configOptions as Json[];
    return true;
  }
  return false;
}
