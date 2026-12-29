/// A Cloud start the platform refused because the acting team has no Cloud plan (`cloud_plan_required`,
/// from the reserve's bind, the start-chat CLI or the App's create). Leo, 2026-11-09, after his Cloud
/// chat failed with the company team picked in the team menu instead of his own account: "i guess is
/// team? it's kinda hard to realize tho". The card says which team it was and offers the person's own.
///
/// The host passes the teams as data (CloudAuth `planRefusalTeams`: the active team's id and every
/// team the person may switch to). The person's own team is known by its id, never its name: the
/// platform's personal team id, `team_` and 20 lowercase hex digits (cmux-platform `personalTeamIdFor`),
/// which the team menu lists as its first row (cmux#39950). Stack's teams carry Stack's own ids, and
/// a Stack team named "Personal" is a legacy machine tenant, not the person's own team.
// TODO(cmux#39950): match the exact id from cmux-cloud-config `identity::personal_team_id`, passed by
// the host, once that helper lands.

export type CloudPlanTeam = { id: string; name: string };

/// What the card shows for a plan refusal in a team: the team's name, and the person's own team to
/// switch to when the team menu lists it. Undefined: the refusal was in the person's own account (or
/// the host named no team), so the card keeps the plan's own words.
export type CloudPlanTeamRefusal = { team: string; switchTo?: CloudPlanTeam };

/// Whether `id` is the platform's personal team id (the form only the person's own team has here).
export function isPersonalTeamId(id: string): boolean {
  if (
    id.length !== 25 ||
    id.charCodeAt(0) !== 116 ||
    id.charCodeAt(1) !== 101 ||
    id.charCodeAt(2) !== 97 ||
    id.charCodeAt(3) !== 109 ||
    id.charCodeAt(4) !== 95
  ) {
    return false;
  }
  for (let i = 5; i < 25; i += 1) {
    const code = id.charCodeAt(i);
    if (!((code >= 48 && code <= 57) || (code >= 97 && code <= 102))) return false;
  }
  return true;
}

function trimNonEmpty(value: string): string | undefined {
  const len = value.length;
  if (len === 0) return undefined;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return value;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

/// The card's team and switch for a `cloud_plan_required` answer's `details`, or undefined when the
/// refusal was not in a team (the person's own account, or no team named).
export function cloudPlanTeamRefusal(details: unknown): CloudPlanTeamRefusal | undefined {
  if (!details || typeof details !== "object") return undefined;
  type Details = { team?: unknown; teams?: unknown; canSwitch?: unknown };
  const { team: activeId, teams: listed, canSwitch } = details as Details;
  if (typeof activeId !== "string" || activeId.length === 0 || isPersonalTeamId(activeId) || !Array.isArray(listed)) {
    return undefined;
  }
  const wantSwitch = canSwitch !== false;
  let activeName: string | undefined;
  let own: CloudPlanTeam | undefined;
  for (let i = 0, len = listed.length; i < len; i += 1) {
    const entry = listed[i];
    if (!entry || typeof entry !== "object") continue;
    const { id, name } = entry as { id?: unknown; name?: unknown };
    if (typeof id !== "string" || id.length === 0 || typeof name !== "string") continue;
    if (activeName === undefined && id === activeId) {
      const trimmed = trimNonEmpty(name);
      if (trimmed !== undefined) {
        activeName = trimmed;
        if (!wantSwitch || own !== undefined) break;
      }
      continue;
    }
    if (wantSwitch && own === undefined && isPersonalTeamId(id)) {
      const trimmed = trimNonEmpty(name);
      if (trimmed !== undefined) {
        own = { id, name: trimmed };
        if (activeName !== undefined) break;
      }
    }
  }
  if (activeName === undefined) return undefined;
  return own ? { team: activeName, switchTo: own } : { team: activeName };
}
