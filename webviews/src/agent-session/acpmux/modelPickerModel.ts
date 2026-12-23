import { knownMark } from "../shared/AgentMark";
import { agentKey } from "../shared/agentKey";
import { agentName } from "./agents";
import { type ModelPickerProps } from "./modelPickerLayout";

/// acpmux's own Claude Code backend (claude_stdio): its every chat offers Ultracode on a model that
/// runs Extra High (claude_stdio/mod.rs `ULTRACODE_OPTION`), so a pick can land it before a chat runs.
export const CLAUDE_STDIO_KIND = "claude-stdio";

export type HarnessChoice = {
  id: string;
  ids: string[];
  name: string;
  family?: string;
  models: {
    id: string;
    /** The profile this row starts, in a heading several profiles share (`group`). */
    harness?: string;
    name?: string;
    shortName?: string;
    family?: string;
    unavailable?: string;
    codexUpdateVersion?: string;
    efforts?: string[];
    effortsDeclared?: boolean;
    defaultEffort?: string;
    fast?: boolean;
    inlineFast?: boolean;
    release?: string;
    /** The Cloud plan's included model: its note, and its row leads (cloudV2Inference.ts). */
    included?: string;
    /** That note in full, its tooltip. */
    includedTitle?: string;
  }[];
  unavailable?: string;
  /** `unavailable` is the agent's own sign-in (acpmux's `probeSignIn`): the picker offers its login. */
  signInRefusal?: true;
  acpmuxHarness?: string;
  login?: string;
  /** The catalog's launcher kind (`_acpmux/models` `kind`): acpmux's own Claude Code backend is
   * CLAUDE_STDIO_KIND. */
  kind?: string;
  pickable: boolean;
  /** A catalog harness this machine does not have: its tab lists, its models cannot start. */
  notInstalled?: boolean;
  /** acpmux is retrying a failed model probe of it: its tab says Checking…, never Unavailable. */
  checking?: true;
  /** A profile from the chat's folder and its state. */
  folder?: ModelPickerProps["catalog"][number]["folder"];
  /** The brand the row's mark draws (a folder profile's icon or family, else its id). */
  mark?: string;
  /** What its models run on when that is no login of the harness's ("Included with your plan"). */
  accountName?: string;
  /** The curated models listed first (topModels/); the rest fold under More models. */
  top?: readonly string[];
};

/// The harness the picker's face draws when the chat names none: its first installed, pickable
/// harness (a bundled catalog harness acpmux does not have is not one), as `current` below picks it.
/// The composer's other chips and the footer's harness item draw the same one (ComposerPickers).
export function pickerFaceHarness(catalog: ModelPickerProps["catalog"]): string | undefined {
  return uniqueHarnesses(catalog).find((entry) => !entry.notInstalled)?.id;
}

// Catalog models can be backed by a lazy native catalog getter. The closed chip needs only
// harness metadata; materialize a group's models when a menu actually asks for them.
export function uniqueHarnesses(catalog: ModelPickerProps["catalog"]): HarnessChoice[] {
  const profiles: HarnessChoice[] = catalog
    .filter((entry) => entry.folder)
    .map((entry) => ({
      id: entry.id,
      ids: [entry.id],
      name: entry.name,
      ...(entry.family ? { family: entry.family } : {}),
      get models() {
        return entry.models;
      },
      unavailable: entry.unavailable,
      acpmuxHarness: entry.id,
      login: entry.auth?.login,
      ...(entry.kind ? { kind: entry.kind } : {}),
      pickable: entry.pickable !== false,
      folder: entry.folder,
      mark: knownMark(entry.icon, entry.family, entry.id),
    }));
  // Terminal and unknown harnesses are routing entries, not installed choices. Every harness the
  // catalog names lists, installed or not, the ones this machine has first (Leo 2026-10-26: "show
  // all harnesses, all models (pi, opencode, prime intellect, etc…)").
  const result: HarnessChoice[] = [];
  const byName = new Map<string, { choice: HarnessChoice; sources: ModelPickerProps["catalog"] }>();
  const ordered = [...catalog.filter((entry) => !entry.notInstalled), ...catalog.filter((entry) => entry.notInstalled)];
  for (const entry of ordered) {
    if (entry.folder || (entry.pickable === false && !entry.notInstalled)) continue;
    const group = entry.endpoint ? undefined : entry.group;
    const name = group ?? agentName(entry.id, entry.name);
    // Distinct agent families that share a display name (e.g. legacy `gemini` and `antigravity`,
    // both named "Antigravity") must stay separate routes for `familyTabs` / `leadRoute`, never
    // collapse into one entry where Gemini CLI's effort-less catalog models or failed probe poison
    // Antigravity's probed list.
    const family = entry.family ?? agentKey(entry.id) ?? entry.id;
    const key = entry.endpoint ? `endpoint:${entry.id}` : group ? `group:${group}` : `name:${name}\u0000${family}`;
    const existing = byName.get(key);
    // An installed harness of the same name already stands for it.
    if (existing && entry.notInstalled) continue;
    if (!existing) {
      const sources = [entry];
      // A shared heading's rows each name the profile they start.
      const rows = (source: (typeof sources)[number]): HarnessChoice["models"] =>
        group ? source.models.map((model) => ({ ...model, harness: source.id })) : source.models;
      let models: HarnessChoice["models"] | undefined;
      const next: HarnessChoice = {
        id: entry.id,
        ids: [entry.id],
        name,
        ...(entry.family ? { family: entry.family } : {}),
        get models() {
          if (!models) {
            models = [...rows(sources[0]!)];
            for (const source of sources.slice(1)) {
              const byId = new Map(models.map((model, index) => [model.id, index] as const));
              for (const model of rows(source)) {
                const index = byId.get(model.id);
                if (index === undefined) {
                  byId.set(model.id, models.length);
                  models.push(model);
                } else if (!models[index]!.efforts?.length && model.efforts?.length) {
                  models[index] = {
                    ...models[index]!,
                    efforts: model.efforts,
                    ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}),
                    ...(model.effortsDeclared !== undefined ? { effortsDeclared: model.effortsDeclared } : {}),
                  };
                }
              }
            }
          }
          return models;
        },
        unavailable: entry.unavailable,
        ...(entry.signInRefusal ? { signInRefusal: true as const } : {}),
        acpmuxHarness: entry.id,
        login: entry.auth?.login,
        ...(entry.kind ? { kind: entry.kind } : {}),
        pickable: true,
        ...(entry.notInstalled ? { notInstalled: true } : {}),
        ...(entry.checking && !entry.signInRefusal ? { checking: true as const } : {}),
        ...(entry.top ? { top: entry.top } : {}),
        ...(entry.mark ? { mark: entry.mark } : {}),
        ...(entry.accountName ? { accountName: entry.accountName } : {}),
      };
      result.push(next);
      byName.set(key, { choice: next, sources });
      continue;
    }
    existing.sources.push(entry);
    existing.choice.ids.push(entry.id);
    existing.choice.family ??= entry.family;
    // A healthy source keeps the merged entry available; a secondary stale source never poisons it.
    if (!entry.unavailable) {
      existing.choice.unavailable = undefined;
      delete existing.choice.signInRefusal;
    }
    existing.choice.top =
      group && existing.choice.top && entry.top
        ? [...new Set([...existing.choice.top, ...entry.top])]
        : (existing.choice.top ?? entry.top);
  }
  return [...result, ...profiles];
}

/** A model name as the chip shows it, without the vendor its mark already draws ("Claude Opus 5.5"
 * under Claude's mark reads "Opus 5.5"; Leo 2026-10-13: the footer "tells too much"). Only Claude's
 * names lead with a vendor word that says nothing else ("Gemini 2.5 Pro" would read as a bare
 * number), and another harness's mark (a gateway's) does not say the vendor. The title keeps the
 * full name. */
export function withoutVendor(name: string, mark?: string): string {
  if (!mark?.toLowerCase().startsWith("claude")) return name;
  return name.replace(/^Claude\s+(?=\S)/, "");
}
