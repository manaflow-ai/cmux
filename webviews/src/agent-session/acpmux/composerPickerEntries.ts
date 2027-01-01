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

/// Legacy Gemini CLI (`gemini`): never a harness of the picker. Antigravity (`agy`) replaced it
/// (Leo, 2026-11-30) and Google no longer serves it to individual sign-ins ("This client is no longer
/// supported for Gemini Code Assist for individuals"). Listed, its bundled catalog models were the
/// Antigravity tab's only usable route while `agy` was still being checked after a launch or an
/// update, so the tab opened on Gemini CLI and a pick started a chat that could never run (Austin
/// 2026-12-16: "we never use gemini please").
export const LEGACY_GEMINI_CLI = "gemini";

const isLegacyGeminiCli = (entry: { id: string; acpmuxHarness?: string | null }): boolean =>
  (entry.acpmuxHarness ?? entry.id) === LEGACY_GEMINI_CLI;

export function composerPickerEntries(
  snapshot: AcpmuxSnapshot,
  pickerCatalog?: PickerCatalog,
  listed = true,
  /** acpmux's health rows: their one verdict says which harness is missing (harness_health/verdict.rs). */
  health?: Readonly<Record<string, HarnessHealth | undefined>>,
): ModelPickerProps["catalog"] {
  if (!pickerCatalog) {
    const out: ModelPickerProps["catalog"] = [];
    for (let i = 0; i < snapshot.catalog.length; i += 1) {
      const entry = snapshot.catalog[i]!;
      if (!isLegacyGeminiCli(entry)) out.push(entry);
    }
    return out;
  }
  const summaryHarness = snapshot.summary?.harness;
  const authByHarness = new Map<string, AcpmuxSnapshot["catalog"][number]["auth"]>();
  const kindByHarness = new Map<string, NonNullable<AcpmuxSnapshot["catalog"][number]["kind"]>>();
  const folderEntries: AcpmuxSnapshot["catalog"][number][] = [];
  for (let i = 0; i < snapshot.catalog.length; i += 1) {
    const entry = snapshot.catalog[i]!;
    if (entry.auth) authByHarness.set(entry.id, entry.auth);
    if (entry.kind) kindByHarness.set(entry.id, entry.kind);
    if (entry.folder && !isLegacyGeminiCli(entry)) folderEntries.push(entry);
  }
  const out: ModelPickerProps["catalog"] = [];
  for (let i = 0; i < pickerCatalog.harnesses.length; i += 1) {
    const entry = pickerCatalog.harnesses[i]!;
    if (isLegacyGeminiCli(entry)) continue;
    const id = entry.acpmuxHarness ?? entry.id;
    const harnessHealth = health?.[id];
    const installerMissing = listed && missingInstaller(id, harnessHealth);
    if (entry.unavailable && !entry.probeFailed && id !== summaryHarness && !installerMissing) continue;
    // The Chief is no harness to pick a model on (Lucas 2026-11-25: "remove chief as a
    // harness"): it picks its own model and lives on Home. A chat that already runs on it keeps
    // it, so its own chip still has its menu.
    if (picksOwnModel(entry.family) && id !== summaryHarness) continue;
    const kind = kindByHarness.get(id);
    const missing = listed && (installerMissing || (entry.pickable && !installedHere(entry.installed, harnessHealth)));
    const projected: ModelPickerProps["catalog"][number] = {
      id,
      name: entry.name,
      models: entry.models,
      auth: authByHarness.get(id),
      pickable: !missing && entry.pickable && (entry.acpmuxHarness !== null || !listed),
    };
    if (entry.endpoint) projected.endpoint = true;
    if (kind) projected.kind = kind;
    if (entry.family) projected.family = entry.family;
    if (!missing) {
      if (entry.unavailable) projected.unavailable = entry.unavailable;
      if (entry.signInRefusal) projected.signInRefusal = true;
      else if (entry.checking) projected.checking = true;
    } else {
      // The picker lists it anyway, with its Install… row (Leo 2026-10-26: "show all harnesses").
      projected.notInstalled = true;
    }
    if (entry.topModels) projected.top = entry.topModels;
    out.push(projected);
  }
  // The chat folder's own profiles are acpmux's alone; the model catalog never lists them.
  for (let i = 0; i < folderEntries.length; i += 1) out.push(folderEntries[i]!);
  return out;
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
