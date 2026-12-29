// The model picker with Cloud picked, or in a chat that runs on a Cloud machine (cmux#51731): it
// lists the agents a Cloud machine carries (Claude Code, Codex, OpenCode, pi:
// web/services/vms/images/agents.ts) with their models, and hides this Mac's own harness profiles
// (claude-sr2, a folder's profile), which exist only here. Each is pickable whatever this Mac has: the
// machine carries the binary, and what lets it run is a connection that serves Cloud (Settings > Cloud >
// Models), not this Mac's install or login. Claude and
// Codex both run once their family is connected for Cloud; a send on one that is not gets the Set up
// Cloud card (cloudSetup.ts, `cloud_setup_required`), whose buttons connect it and start the chat again.
// Its last row opens Settings > Cloud, where the person sets up more ways to reach models on Cloud.
import type { AcpmuxSnapshot } from "./model";
import type { ModelPickerProps } from "./modelPickerLayout";
import { CLOUD_MACHINE_AGENTS } from "./harnessModes";
import { postNative } from "./native";
import { chatPlace, routeOnOwnCloud } from "./chatMachine";
import type { CloudServed } from "./cloudServed";
import { agentBrand } from "../shared/agentBrand";

type Entry = ModelPickerProps["catalog"][number];

/** True when the composer's chat starts on, or runs on, a Cloud machine, or Auto may start it there
 *  (`cloudPicker`: Cloud and Auto share one picker, apart from This Mac's). */
export function pickerOnCloud(snapshot: AcpmuxSnapshot): boolean {
  return (
    snapshot.startsOnCloud === true ||
    (snapshot.cloudPicker === true && (snapshot.summary?.turnCount ?? 0) === 0) ||
    snapshot.summary?.hostKind === "cloud" ||
    routeOnOwnCloud(chatPlace(snapshot))
  );
}

/** The picker's entries for a Cloud machine: only the agents it carries, each pickable, in the given
 *  order. A local install or sign-in says nothing about the machine, so none is marked missing. */
export function cloudPickerEntries(entries: readonly Entry[]): Entry[] {
  const result: Entry[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.folder || !CLOUD_MACHINE_AGENTS.has(entry.id.toLowerCase())) continue;
    const { notInstalled: _notInstalled, unavailable: _unavailable, ...rest } = entry;
    result.push({ ...rest, pickable: true });
  }
  return result;
}

/// The brands of the agents a Cloud machine carries (Claude, OpenAI for Codex, OpenCode, pi).
const MACHINE_BRANDS: ReadonlySet<string> = (() => {
  const brands = new Set<string>();
  for (const id of CLOUD_MACHINE_AGENTS) {
    const brand = agentBrand(id);
    if (brand) brands.add(brand);
  }
  return brands;
})();

/// The brand the picker draws and groups `entry` under: its icon's, then its family's, then its id's
/// (AgentMark.tsx `knownMark`, quickModelMenuModel.ts `groupKey`).
function brandOf(entry: Entry): string | undefined {
  return agentBrand(entry.icon) || agentBrand(entry.family) || agentBrand(entry.id);
}

function addAll(target: Set<string>, items: readonly string[] | undefined): void {
  if (!items) return;
  for (let i = 0; i < items.length; i += 1) target.add(items[i]!);
}

/** The picker's entries on Cloud when the host says what Cloud serves (`cloud.readiness`, cloudServed.ts):
 *  the machine's agents, the harnesses the host names, and other products' harnesses (they list as
 *  "Runs on Cloud soon"). Never this Mac's own launch profiles of a machine agent (`claude-sr2`: icon
 *  `claude`, a Claude Code launcher only this Mac has) or a folder's profile: drawn with the agent's mark,
 *  they fold into its tab, and its account card listed them as accounts of the Cloud machine
 *  (cmux#66503). */
export function cloudServedEntries(entries: readonly Entry[], served: CloudServed): Entry[] {
  const named = new Set<string>();
  addAll(named, served.servedHarnesses);
  addAll(named, served.pendingHarnesses);
  addAll(named, served.unavailableEndpointHarnesses);
  const result: Entry[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.folder) continue;
    if (CLOUD_MACHINE_AGENTS.has(entry.id.toLowerCase()) || named.has(entry.id)) {
      result.push(entry);
      continue;
    }
    const brand = brandOf(entry);
    if (!brand || !MACHINE_BRANDS.has(brand)) result.push(entry);
  }
  return result;
}

/** Opens Settings > Cloud: the app's Open Settings on its Cloud page (AgentPaneModel+Actions.swift
 *  `settingsActions`), on the person's click. */
export function openCloudSettings(
  post: (method: string, params: Record<string, unknown>) => Promise<unknown> = postNative,
): void {
  void post("action.run", { id: "openSettings" }).catch(() => undefined);
}
