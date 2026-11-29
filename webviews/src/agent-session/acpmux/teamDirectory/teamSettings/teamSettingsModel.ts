// RFD 0170 phase 4 as acpmux answers it: the customization page (`_acpmux/team/customization`, and
// `_acpmux/team/customize`'s answer to a write) and `Open in cmux` for one Slack message
// (`_acpmux/team/handoff`), built in cmux-team-messaging settings.rs, customization.rs and
// handoff.rs and served by acpmux server/team_settings.rs. Rust resolves the person's choices over
// the team's, filters the spaces to the readable ones, holds wake to where it is granted and decides
// the handoff (open, unbound, echo, invalid). This file narrows the JSON to what the panel draws,
// names why a read or write had no answer, and builds a write's next choice from the stored one.
import type { RefKey } from "../teamDirectoryModel";
import { directoryReason, type DirectoryReason } from "../teamDirectoryModel";

/// cmux-team-messaging model.rs `Notify`.
export type Notify = "inbox" | "digest" | "muted";
/// cmux-team-messaging delivery.rs `DeliveryMode`.
export type ComposeMode = "fyi" | "ask" | "wake";
/// settings.rs `Scope`: whose choices a write sets.
export type Scope = "person" | "team";

/// customization.rs `Customization`: one scope's choices; an unset field is "no choice here".
/// `sections` and `templates` are kept as they came and written back untouched.
export type Customization = {
  spacesFirst?: string[];
  sections?: string[];
  notify?: Notify;
  composeMode?: ComposeMode;
  agentLabels?: Record<string, string>;
  templates?: unknown[];
};
export type Effective = {
  spacesFirst: string[];
  sections: string[];
  notify: Notify;
  composeMode: ComposeMode;
  agentLabels: Record<string, string>;
};
export type SettingsSpace = { id: string; title: string; pinned: boolean; notify: Notify };
export type SettingsAgent = { id: string; handle: string; shownAs: string; label?: string; composeMode: ComposeMode };
/// settings.rs `CustomizationView`.
export type CustomizationPage = {
  teamId: string;
  effective: Effective;
  team: Customization;
  person?: Customization;
  spaces: SettingsSpace[];
  agents: SettingsAgent[];
  canEditPerson: boolean;
  canEditTeam: boolean;
  truncated: boolean;
};

/// handoff.rs `SlackMessage`: one Slack message as the bridge or a Slack link hands it over.
export type SlackMessage = { workspace: string; channel: string; ts: string; threadTs?: string; origin?: string };
/// settings.rs `HandoffView`: handoff.rs `Handoff` (tagged `handoff`) plus whether the viewer may read
/// the thread an open names. The handoff never grants reading it.
export type HandoffAnswer =
  | { handoff: "open"; slack: RefKey; thread: RefKey; readable?: boolean }
  | { handoff: "unbound"; slack: RefKey }
  | { handoff: "echo" }
  | { handoff: "invalid" };

/// Why a write was refused (settings.rs `SettingsError::reason`), or the read reasons People names.
export type SettingsReason = DirectoryReason | "notAdmin" | "personOnly" | "refused";

const WRITE_REASONS: Record<string, SettingsReason> = {
  customization_not_admin: "notAdmin",
  customization_person_only: "personOnly",
  customization_not_member: "notVisible",
  customization_too_large: "refused",
  customization_bad_id: "refused",
  customization_store_full: "refused",
  customization_bad_shape: "refused",
  team_settings_not_saved: "refused",
};

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" ? (value as Record<string, unknown>) : undefined;
const list = <T>(value: unknown): T[] => (Array.isArray(value) ? (value as T[]) : []);

/// A failed read or write's reason, from the RPC error's `data.reason` (server/team_settings.rs).
export function settingsReason(error: unknown): SettingsReason {
  const reason = record(record(error)?.data)?.reason;
  if (typeof reason === "string" && WRITE_REASONS[reason]) return WRITE_REASONS[reason];
  return directoryReason(error);
}

export function readCustomization(value: unknown): CustomizationPage | undefined {
  const v = record(value);
  const effective = record(v?.effective);
  if (!v || typeof v.teamId !== "string" || !effective) return undefined;
  return {
    teamId: v.teamId,
    effective: {
      spacesFirst: list<string>(effective.spacesFirst),
      sections: list<string>(effective.sections),
      notify: (effective.notify as Notify) ?? "inbox",
      composeMode: (effective.composeMode as ComposeMode) ?? "ask",
      agentLabels: (record(effective.agentLabels) as Record<string, string>) ?? {},
    },
    team: (record(v.team) as Customization) ?? {},
    ...(record(v.person) ? { person: v.person as Customization } : {}),
    spaces: list<SettingsSpace>(v.spaces),
    agents: list<SettingsAgent>(v.agents),
    canEditPerson: v.canEditPerson === true,
    canEditTeam: v.canEditTeam === true,
    truncated: v.truncated === true,
  };
}

export function readHandoff(value: unknown): HandoffAnswer | undefined {
  const v = record(value);
  switch (v?.handoff) {
    case "open":
      return record(v.slack) && record(v.thread) ? (v as HandoffAnswer) : undefined;
    case "unbound":
      return record(v.slack) ? (v as HandoffAnswer) : undefined;
    case "echo":
    case "invalid":
      return { handoff: v.handoff };
    default:
      return undefined;
  }
}

/// The scopes the viewer may write, person first (an agent writes neither and only reads).
export function editableScopes(page: CustomizationPage): Scope[] {
  return [...(page.canEditPerson ? (["person"] as const) : []), ...(page.canEditTeam ? (["team"] as const) : [])];
}

/// The stored choice a write in `scope` starts from: the write sends it whole with one field changed.
export function storedChoice(page: CustomizationPage, scope: Scope): Customization {
  return (scope === "team" ? page.team : page.person) ?? {};
}

/// Pinning or unpinning a space. A scope with no pins of its own inherits the pins in force
/// (resolve: a person's non-empty pins replace the team's), so the toggle starts from those and the
/// other pins stay where they were.
export function togglePin(page: CustomizationPage, scope: Scope, spaceId: string): Customization {
  const stored = storedChoice(page, scope);
  const own = stored.spacesFirst ?? [];
  const from = own.length > 0 ? own : scope === "person" ? page.effective.spacesFirst : [];
  const spacesFirst = from.includes(spaceId) ? from.filter((id) => id !== spaceId) : [...from, spaceId];
  return { ...stored, spacesFirst };
}

/// An agent's label set or, when blank, cleared.
export function withLabel(page: CustomizationPage, scope: Scope, agentId: string, label: string): Customization {
  const stored = storedChoice(page, scope);
  const agentLabels = { ...(stored.agentLabels ?? {}) };
  if (label.trim()) agentLabels[agentId] = label.trim();
  else delete agentLabels[agentId];
  return { ...stored, agentLabels };
}
