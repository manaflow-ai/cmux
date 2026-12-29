// What the Cloud options menu shows and what a Cloud send names from it (types.ts). Plain functions: the menu
// (CloudOptionsMenu.tsx) draws these rows, the send (pane/useCloudSend.ts) takes `cloudOptionsForSend`.
//   cloud.snapshot.list {}  -> { snapshots: [{ id, name?, createdAt? }] } (or the bare list)
import type { CloudTeamRow } from "../cloudMachines";
import {
  CLOUD_PLAN_IDS,
  CLOUD_PLANS,
  CLOUD_SIZES,
  isCloudSize,
  sizeFits,
  type CloudPlanId,
  type CloudPlanView,
  type CloudSize,
} from "../cloudPlans";
import type { CloudEnvVar, CloudOptionsState } from "./types";
import { environmentForStart } from "../cloudEnvironmentChoice";
import { intl } from "../../../ui/intl";

/// The ladder's short names on the chip and rows (sizes, never translated).
const SIZE_SHORT: Record<CloudSize, string> = { sm: "S", md: "M", lg: "L", xl: "XL", "2xl": "2XL" };

export function cloudSizeShort(size: CloudSize): string {
  return SIZE_SHORT[size];
}

/// Compact one-line spec for the Capy-style Cloud options menu ("4 CPU / 8 GB").
const SIZE_COMPACT: Record<CloudSize, string> = {
  sm: "2 CPU / 4 GB",
  md: "4 CPU / 8 GB",
  lg: "8 CPU / 16 GB",
  xl: "16 CPU / 32 GB",
  "2xl": "32 CPU / 64 GB",
};

export function cloudSizeCompact(size: CloudSize): string {
  return SIZE_COMPACT[size];
}

/// Short plan tier name for locked size pills ("Plus", "Pro", "Max"; product names, never translated).
const PLAN_BADGE: Record<CloudPlanId, string> = {
  // l10n-allow: product tier names, never translated.
  next_plus: "Plus",
  // l10n-allow: product tier names, never translated.
  next_pro: "Pro",
  // l10n-allow: product tier names, never translated.
  next_max: "Max",
  // l10n-allow: product tier names, never translated.
  pro: "Pro",
  // l10n-allow: product tier names, never translated.
  max: "Max",
};

export function cloudPlanBadgeName(plan: CloudPlanId): string {
  return PLAN_BADGE[plan];
}

/// vCPUs per ladder size (cmux-platform domain/Sizes.ts), for the plan a locked size needs.
const SIZE_CPU: Record<CloudSize, number> = { sm: 2, md: 4, lg: 8, xl: 16, "2xl": 32 };

/// The smallest plan the pricing card offers whose largest machine holds `size`; none when no plan does.
export function upgradePlanFor(size: CloudSize): CloudPlanId | undefined {
  const needed = SIZE_CPU[size];
  for (let i = 0; i < CLOUD_PLAN_IDS.length; i += 1) {
    const plan = CLOUD_PLAN_IDS[i]!;
    if (CLOUD_PLANS[plan].cpu >= needed) return plan;
  }
  return undefined;
}

/// One size row: locked when the plan's largest is smaller (the server's `max_size`; a plan that names none
/// locks nothing, the server decides) or there is no Cloud plan at all, with the plan that would include it.
export type CloudSizeRow = { size: CloudSize; locked: boolean; upgradePlan?: CloudPlanId };

export function cloudSizeRows(plan: CloudPlanView): CloudSizeRow[] {
  const maxSize = plan.state === "active" ? plan.maxSize : null;
  // No Cloud plan (an explicit `none`): every size is locked and names the smallest plan that includes it.
  const none = plan.state === "none";
  const rows: CloudSizeRow[] = [];
  for (let i = 0; i < CLOUD_SIZES.length; i += 1) {
    const size = CLOUD_SIZES[i]!;
    if (!none && sizeFits(size, maxSize)) {
      rows.push({ size, locked: false });
      continue;
    }
    const row: CloudSizeRow = { size, locked: true };
    const upgradePlan = upgradePlanFor(size);
    if (upgradePlan) row.upgradePlan = upgradePlan;
    rows.push(row);
  }
  return rows;
}

/// The picked size if the plan still allows it; a size the plan no longer includes (a downgrade, another team)
/// goes as none, so the host's default applies instead of a start the platform refuses.
export function allowedSize(size: string | undefined, plan: CloudPlanView): CloudSize | undefined {
  if (!isCloudSize(size)) return undefined;
  const maxSize = plan.state === "active" ? plan.maxSize : null;
  return sizeFits(size, maxSize) ? size : undefined;
}

/// The chip's words: the picked team's name (when not the active one) and the size's short name, joined by
/// " · "; undefined when nothing is picked (the chip then reads its label).
export function cloudOptionsFace(
  value: CloudOptionsState,
  teams: readonly CloudTeamRow[],
  snapshotName?: string,
): string | undefined {
  const parts: string[] = [];
  if (value.team) {
    for (let i = 0; i < teams.length; i += 1) {
      const row = teams[i]!;
      if (row.id === value.team && !row.active) {
        parts.push(row.name);
        break;
      }
    }
  }
  if (isCloudSize(value.size)) parts.push(cloudSizeShort(value.size));
  if (value.snapshot && snapshotName) parts.push(snapshotName);
  return parts.length > 0 ? parts.join(" · ") : undefined;
}

/// One snapshot the menu lists.
export type CloudSnapshotRow = { id: string; name: string; createdAt?: string };

/// The `cloud.snapshot.list` reply's snapshots, newest first; malformed rows are dropped.
export function cloudSnapshotsFromReply(reply: unknown): CloudSnapshotRow[] {
  const listed = Array.isArray(reply) ? reply : (reply as { snapshots?: unknown } | null | undefined)?.snapshots;
  if (!Array.isArray(listed)) return [];
  const rows: CloudSnapshotRow[] = [];
  for (let i = 0; i < listed.length; i += 1) {
    const raw = listed[i] as
      | { id?: unknown; name?: unknown; createdAt?: unknown; created_at?: unknown }
      | null
      | undefined;
    if (!raw || typeof raw.id !== "string" || !raw.id) continue;
    const trimmedName = typeof raw.name === "string" ? raw.name.trim() : "";
    const name = trimmedName || raw.id;
    const at =
      typeof raw.createdAt === "string"
        ? raw.createdAt
        : typeof raw.created_at === "string"
          ? raw.created_at
          : undefined;
    rows.push(at ? { id: raw.id, name, createdAt: at } : { id: raw.id, name });
  }
  if (rows.length > 1) {
    const collator = intl.Collator();
    rows.sort((a, b) => collator.compare(b.createdAt ?? "", a.createdAt ?? ""));
  }
  return rows;
}

const ENV_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/// Variables that can go: a valid name, one per name and scope (the last wins). A folder entry goes as its
/// `secretRef` only (`folder:<file>#<NAME>`): the app reads the value on this Mac at delivery, so a value a
/// folder entry holds never leaves the page. A key-shaped folder name goes too: the app sends its value through the
/// vault, pinned to its host, never as plaintext on the machine (CmuxNextAccounts CloudChatEnv.swift `plan`).
export function sendableEnvVars(vars: readonly CloudEnvVar[] | undefined): CloudEnvVar[] {
  if (!vars || vars.length === 0) return [];
  const kept = new Map<string, CloudEnvVar>();
  for (let i = 0; i < vars.length; i += 1) {
    const entry = vars[i]!;
    const name = entry.name.trim();
    if (!ENV_NAME.test(name)) continue;
    if (entry.scope === "dependency") {
      if (entry.value === undefined && !entry.secretRef) continue;
      const next: CloudEnvVar = { name, scope: "dependency" };
      if (entry.value !== undefined) next.value = entry.value;
      if (entry.secretRef) next.secretRef = entry.secretRef;
      kept.set(`dependency:${name}`, next);
    } else {
      if (!entry.secretRef) continue;
      const next: CloudEnvVar = { name, scope: "folder", secretRef: entry.secretRef };
      if (entry.secret) next.secret = true;
      kept.set(`folder:${name}`, next);
    }
  }
  return Array.from(kept.values());
}

/// What a Cloud send names from the options: the team only when it is not the active one (the host switches
/// to it first), a size the plan allows (none picked: none, so the app's Default Machine Size applies), the snapshot, the environment section's pick (Auto: none; the send prefers it over the environment chip's),
/// variables that can go, the MCP servers picked.
export function cloudOptionsForSend(
  value: CloudOptionsState,
  plan: CloudPlanView,
  teams: readonly CloudTeamRow[],
): {
  team?: string;
  size?: CloudSize;
  snapshot?: string;
  environment?: string;
  envVars?: CloudEnvVar[];
  mcpServers?: string[];
} {
  let activeTeam: string | undefined;
  let listed = teams.length === 0;
  for (let i = 0; i < teams.length; i += 1) {
    const row = teams[i]!;
    if (activeTeam === undefined && row.active) activeTeam = row.id;
    if (!listed && row.id === value.team) listed = true;
  }
  // A team the account no longer lists (a project's remembered pick, chatCloudOptions.ts) goes as none: the active team.
  const out: {
    team?: string;
    size?: CloudSize;
    snapshot?: string;
    environment?: string;
    envVars?: CloudEnvVar[];
    mcpServers?: string[];
  } = {};
  if (value.team && value.team !== activeTeam && listed) out.team = value.team;
  const size = allowedSize(value.size, plan);
  if (size) out.size = size;
  if (value.snapshot) out.snapshot = value.snapshot;
  const environment = environmentForStart(value.environment);
  if (environment) out.environment = environment;
  const envVars = sendableEnvVars(value.envVars);
  if (envVars.length > 0) out.envVars = envVars;
  if (value.mcpServers !== undefined) {
    const servers: string[] = [];
    for (let i = 0; i < value.mcpServers.length; i += 1) {
      const id = value.mcpServers[i];
      if (typeof id === "string" && id.length > 0) servers.push(id);
    }
    out.mcpServers = servers;
  }
  return out;
}
