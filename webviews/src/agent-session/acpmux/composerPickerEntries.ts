import { missingInstaller } from "./harnesses/harnessRows";
import { installedHere, type HarnessHealth } from "./harnessHealthNoticeModel";
import type { AcpmuxSnapshot } from "./model";
import { picksOwnModel } from "./agents";
import type { PickerCatalog } from "./modelCatalogData";
import { pickerFaceHarness } from "./modelPickerModel";
import type { ModelPickerProps } from "./modelPickerLayout";

/** The composer's existing catalog projection, shared with its pre-send health notice. */
/** `listed`: acpmux has answered with its harnesses. Before it has, a catalog harness is no
 *  missing one: its bundled models are the menu's rows, pickable by the catalog id, which is
 *  acpmux's own (Leo 2026-11-08: "we know what the models are"). Only an answered list says
 *  which harness is not installed. */
/// Catalog harnesses whose bundled list is no stand-in before acpmux has answered. The Gemini tab's
/// catalog list is Gemini CLI's (every Gemini API model: 4 Neon, Carbon, Argon, …), while the route a
/// Mac usually has is Antigravity (`agy acp`), whose list only acpmux knows and which runs fewer
/// (Gemini 4 Neon only with a Gemini API key or ADC, not a Google sign-in). Listing the catalog's
/// first made the tab flip from that list to agy's once acpmux answered, and a pick of a model agy
/// does not offer never ran (cmux#57125). Until then the tab waits for the reported list.
const LISTS_ONCE_HARNESSES_LISTED: ReadonlySet<string> = new Set(["gemini"]);

export function composerPickerEntries(
  snapshot: AcpmuxSnapshot,
  pickerCatalog?: PickerCatalog,
  listed = true,
  /** acpmux's health rows: their one verdict says which harness is missing (harness_health/verdict.rs). */
  health?: Readonly<Record<string, HarnessHealth | undefined>>,
): ModelPickerProps["catalog"] {
  const summary = snapshot.summary;
  const authByHarness = new Map(
    snapshot.catalog.flatMap((entry) => (entry.auth ? [[entry.id, entry.auth] as const] : [])),
  );
  const kindByHarness = new Map(
    snapshot.catalog.flatMap((entry) => (entry.kind ? [[entry.id, entry.kind] as const] : [])),
  );
  return pickerCatalog
    ? [
        ...pickerCatalog.harnesses
          .filter(
            (entry) =>
              !entry.unavailable ||
              entry.probeFailed ||
              (entry.acpmuxHarness ?? entry.id) === summary?.harness ||
              (listed && missingInstaller(entry.acpmuxHarness ?? entry.id, health?.[entry.acpmuxHarness ?? entry.id])),
          )
          // The Chief is no harness to pick a model on (Lucas 2026-11-25: "remove chief as a
          // harness"): it picks its own model and lives on Home. A chat that already runs on it keeps
          // it, so its own chip still has its menu.
          .filter((entry) => !picksOwnModel(entry.family) || (entry.acpmuxHarness ?? entry.id) === summary?.harness)
          .map((entry) => {
            const id = entry.acpmuxHarness ?? entry.id;
            const kind = kindByHarness.get(id);
            const missing =
              listed &&
              (missingInstaller(id, health?.[id]) || (entry.pickable && !installedHere(entry.installed, health?.[id])));
            return {
              id,
              ...(entry.endpoint ? { endpoint: true as const } : {}),
              ...(entry.requiresInferenceMode !== undefined
                ? { requiresInferenceMode: entry.requiresInferenceMode }
                : {}),
              ...(kind ? { kind } : {}),
              name: entry.name,
              models: !listed && LISTS_ONCE_HARNESSES_LISTED.has(entry.id) ? [] : entry.models,
              auth: authByHarness.get(id),
              ...(entry.family ? { family: entry.family } : {}),
              ...(!missing && entry.unavailable ? { unavailable: entry.unavailable } : {}),
              ...(!missing && entry.signInRefusal ? { signInRefusal: true as const } : {}),
              ...(!missing && entry.checking && !entry.signInRefusal ? { checking: true as const } : {}),
              pickable: !missing && entry.pickable && (entry.acpmuxHarness !== null || !listed),
              // The picker lists it anyway, with its Install… row (Leo 2026-10-26: "show all harnesses").
              ...(missing ? { notInstalled: true as const } : {}),
              ...(entry.topModels ? { top: entry.topModels } : {}),
            };
          }),
        // The chat folder's own profiles are acpmux's alone; the model catalog never lists them.
        ...snapshot.catalog.filter((entry) => entry.folder),
      ]
    : snapshot.catalog;
}

/** Read the chip's harness without selecting one or changing the daemon's default. */
export function composerHealthHarness(
  snapshot: AcpmuxSnapshot,
  pickerCatalog: PickerCatalog,
  listed = true,
): string | undefined {
  if (snapshot.summary?.harness || snapshot.sessionId) return snapshot.summary?.harness;
  const entries = composerPickerEntries(snapshot, pickerCatalog, listed);
  return pickerFaceHarness(entries) ?? entries[0]?.id;
}
