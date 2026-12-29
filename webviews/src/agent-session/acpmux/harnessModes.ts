// l10n-allow-file: harness mode names and descriptions appear exactly as each harness's own app shows them (like model names), never reworded by cmux. Menu headings and the Recommended badge are pane strings (Localizable.xcstrings).
// The mode menu lists the harness's OWN modes, labels, descriptions and order (Leo 2026-10-21: "WHY ARE YOU HALLUCINATING THINGS?"). acpmux and the Codex bridge report mode ids; unlisted harnesses show what they report.

import type { StringKey } from "./i18n";
import { OPEN_CODE_ASK, OPEN_CODE_FULL } from "./openCodePolicy";

/** Composer-only OpenCode permission rows. OpenCode's ACP session has no native mode list;
 * these ids are translated by the host into its enforcement policy. */
export const OPENCODE_ACCESS_ROWS: readonly HarnessModeRow[] = [
  {
    id: OPEN_CODE_ASK,
    name: "Ask for approval",
    description: "Ask when OpenCode requests permission",
    icon: "hand",
  },
  {
    id: OPEN_CODE_FULL,
    name: "Full access",
    description: "Automatically approve OpenCode requests in this chat",
    icon: "shield-alert",
  },
];

export type ModeIconName = "hand" | "terminal-shield" | "shield-alert";

export type HarnessModeRow = {
  /** Mode id reported over ACP (`availableModes[].id`). */
  id: string;
  name: string;
  description: string;
  /** The harness marks this mode as its recommended one. */
  recommended?: boolean;
  /** The row's icon as the harness's menu draws it; none means no icon column. */
  icon?: ModeIconName;
};

export type HarnessModeMenu = {
  /** Menu heading, a pane string. `undefined` uses the picker's own "Mode" label. */
  heading?: StringKey;
  /** Rows show number keys 1 to 9, as Claude Code's mode menu does. */
  numbered: boolean;
  rows: readonly HarnessModeRow[];
  /** Ids only acpmux or a bridge adds: shown only while current. */
  hidden: readonly string[];
  /** Mode skipping every approval (acpmux `FULL_ACCESS_MODES`, hub/start_mode.rs): where acpmux starts a chat when none was chosen. */
  highest: string;
  /** Mode a Cloud-machine chat starts in when it asks: a start level that asks, or a machine held to the remote `ask` policy (team machine, phone), uses the asking mode (acpmux `web_modes.rs`: Claude's `ASKING_MODES` first row, Codex bridge's `BRIDGE_ASKING_MODES`). The person's own machine uses [`cloudStartMode`].
   *  `name` labels a mode the menu does not list (the bridge's `ask`). */
  remoteStart: { id: string; name?: string };
  /** One more mode a Cloud start may be picked into besides the asking and highest ones (Claude Code's Auto). A new Cloud chat with no pick starts in the highest mode (cmux-tui agent_session_start_auto.rs `cloud_default_mode`). */
  cloudPickable?: string;
};

/** Claude Code's Mode menu: five permission modes (`--permission-mode` ids), in its order. */
const CLAUDE: HarnessModeMenu = {
  numbered: true,
  rows: [
    { id: "auto", name: "Auto", description: "Claude handles permission decisions", recommended: true },
    { id: "default", name: "Manual", description: "Always ask before making changes" },
    { id: "acceptEdits", name: "Accept edits", description: "Automatically accept all file edits" },
    { id: "plan", name: "Plan", description: "Create a plan before making changes" },
    { id: "bypassPermissions", name: "Bypass permissions", description: "Accepts all permissions" },
  ],
  hidden: [],
  highest: "bypassPermissions",
  remoteStart: { id: "default" },
  // Lawrence 2026-11-20: "we need to support auto mode for cloud mode for claude harness": a pick.
  // 2026-12-02: "for the cloud chats, give all permissions please": the start stays in Bypass permissions.
  cloudPickable: "auto",
};

/** Codex's approval menu. Bridge (cmux-codex-acp `config.rs` `MODES`) runs Codex's default as `agent`, full access as `agent-full-access`; Approve for me shows once reported as `auto-review`. Bridge `ask` and `read-only` are acpmux policy modes, not Codex's menu. */
const CODEX: HarnessModeMenu = {
  heading: "picker.codexApprovalHeading",
  numbered: false,
  rows: [
    {
      id: "agent",
      name: "Ask for approval",
      description: "Always ask to edit external files and use the internet",
      icon: "hand",
    },
    {
      id: "auto-review",
      name: "Approve for me",
      description: "Only ask for actions detected as potentially unsafe",
      icon: "terminal-shield",
    },
    {
      id: "agent-full-access",
      name: "Full access",
      description: "Unrestricted access to the internet and any file on your computer",
      icon: "shield-alert",
    },
  ],
  hidden: ["ask", "read-only"],
  highest: "agent-full-access",
  // cmux-codex-acp `config.rs` `MODES` names it "Ask".
  remoteStart: { id: "ask", name: "Ask" },
};

type MenuMeta = {
  readonly rowIds: ReadonlySet<string>;
  readonly hiddenIds: ReadonlySet<string>;
  readonly rowById: ReadonlyMap<string, HarnessModeRow>;
  readonly highestRow: HarnessModeRow | undefined;
  readonly remoteStartId: string;
  readonly remoteStartName: string;
  readonly pickableIds: readonly string[];
};

function buildMenuMeta(menu: HarnessModeMenu): MenuMeta {
  const rowIds = new Set<string>();
  const rowById = new Map<string, HarnessModeRow>();
  for (let i = 0; i < menu.rows.length; i += 1) {
    const row = menu.rows[i]!;
    rowIds.add(row.id);
    if (!rowById.has(row.id)) rowById.set(row.id, row);
  }
  const hiddenIds = new Set<string>(menu.hidden);
  const highestRow = rowById.get(menu.highest);
  const remoteStartId = menu.remoteStart.id;
  const remoteStartName = rowById.get(remoteStartId)?.name ?? menu.remoteStart.name ?? remoteStartId;
  const pickableIds: string[] = [remoteStartId];
  if (menu.cloudPickable !== undefined) pickableIds.push(menu.cloudPickable);
  pickableIds.push(menu.highest);
  return { rowIds, hiddenIds, rowById, highestRow, remoteStartId, remoteStartName, pickableIds };
}

const CLAUDE_META = buildMenuMeta(CLAUDE);
const CODEX_META = buildMenuMeta(CODEX);
const customMenuMeta = new WeakMap<HarnessModeMenu, MenuMeta>();

function menuMeta(menu: HarnessModeMenu): MenuMeta {
  if (menu === CLAUDE) return CLAUDE_META;
  if (menu === CODEX) return CODEX_META;
  let meta = customMenuMeta.get(menu);
  if (meta === undefined) {
    meta = buildMenuMeta(menu);
    customMenuMeta.set(menu, meta);
  }
  return meta;
}

/** The family's own menu (by acpmux family, else harness id: a second Claude account's profile is `claude-…`), when the harness reports at least one of its modes. Adapters reporting other ids show what they report. */
export function harnessModeMenu(
  family: string | undefined,
  harness: string | undefined,
  reported: readonly string[],
): HarnessModeMenu | undefined {
  const menu = familyMenu(family, harness);
  if (!menu) return undefined;
  const { rowIds } = menuMeta(menu);
  for (let i = 0; i < reported.length; i += 1) {
    if (rowIds.has(reported[i]!)) return menu;
  }
  return undefined;
}

/** Family's highest permission level (Claude's Bypass permissions, Codex's Full access): the mode to show and start in when nothing chose one (Leo 2026-10-23: "if you don't know what to switch to, typically just switch to the highest permission level"). None for unlisted harnesses. */
export function highestMode(family: string | undefined, harness: string | undefined): HarnessModeRow | undefined {
  const menu = familyMenu(family, harness);
  return menu ? menuMeta(menu).highestRow : undefined;
}

/** Asking mode a new chat starts in on a Cloud machine when it asks (`remoteStart`), named as the harness's menu names it. None for unlisted harnesses: the machine decides and the chip shows its generic label. */
export function remoteStartMode(
  family: string | undefined,
  harness: string | undefined,
): { id: string; name: string } | undefined {
  const menu = familyMenu(family, harness);
  if (!menu) return undefined;
  const meta = menuMeta(menu);
  return { id: meta.remoteStartId, name: meta.remoteStartName };
}

/** acpmux's full-access mode ids (`FULL_ACCESS_MODES`, hub/start_mode.rs): a start-mode answer in one means new chats start in full access. */
const FULL_ACCESS_MODE_IDS: ReadonlySet<string> = new Set([
  "bypassPermissions",
  "agent-full-access",
  "full-access",
  "yolo",
  "allowAll",
]);

/** Mode a new chat starts in on the person's own Cloud machine when none was picked: the person's start level, carried by the start (`permission_mode`, cmux-tui agent_session_start.rs `start_policy`) and answered by this Mac's acpmux (`level`; `null`: none set; `undefined`: no answer yet). Full access, the default, gives the family's highest mode (Claude's Bypass permissions; 2026-12-02: "for the cloud chats, give all permissions please"), also before any answer or when acpmux has none for that agent. A level that asks gives [`remoteStartMode`]. None for unlisted harnesses. */
export function cloudStartMode(
  family: string | undefined,
  harness: string | undefined,
  level: { modeId: string } | null | undefined,
): { id: string; name: string } | undefined {
  const menu = familyMenu(family, harness);
  if (!menu) return undefined;
  const meta = menuMeta(menu);
  const highest = meta.highestRow;
  if (!highest || (level?.modeId && !FULL_ACCESS_MODE_IDS.has(level.modeId))) {
    return { id: meta.remoteStartId, name: meta.remoteStartName };
  }
  return { id: highest.id, name: highest.name };
}

/** Modes a Cloud start can be picked into: asking mode, `cloudPickable` (Claude's Auto) and highest level. Other non-asking modes (Accept edits) need the person's own proof, which a Cloud start does not carry. None for unlisted harnesses. */
export function cloudPickableModes(family: string | undefined, harness: string | undefined): string[] | undefined {
  const menu = familyMenu(family, harness);
  return menu ? menuMeta(menu).pickableIds.slice() : undefined;
}

/** Agent a Cloud machine starts when the send names none: acpmux's default, Claude (default_harness.rs). */
export const CLOUD_DEFAULT_AGENT = "claude";

/** Built-in UniiChat harness (acpmux config/discover.rs UNIICHAT_PROFILE), bundled with every acpmux so a Mac with no agent CLI still shows it. Tools run on its server; no permission modes on a machine. */
const UNII = "unii";

/** Agent a Cloud start runs for a chat on HARNESS, and whether the send names it. Claude, Codex, OpenCode, pi, Gemini and Grok are named; a Mac-only Claude/Codex profile runs its base agent; others start the machine default. UniiChat is left out of the send, so the default (Claude) starts, which the Mode chip names. The chip and every Cloud send read this answer. */
export function cloudStartAgent(
  family: string | undefined,
  harness: string | undefined,
): { family: string | undefined; harness: string | undefined; named: boolean } {
  const primary = family ?? harness;
  if (!primary) return { family: CLOUD_DEFAULT_AGENT, harness: CLOUD_DEFAULT_AGENT, named: false };
  const primaryLower = primary.toLowerCase();
  // No harness yet (none installed, or still listing): the send names none.
  if (primaryLower === UNII || (harness !== undefined && harness.toLowerCase() === UNII))
    return { family: CLOUD_DEFAULT_AGENT, harness: CLOUD_DEFAULT_AGENT, named: false };
  // A Mac-only profile routing Claude Code or Codex (claude-sr2, claude-cr, codex-acp: harness file in ~/.config/cmux/harnesses or discovered launcher) isn't on a Cloud machine, which carries the agents themselves (web/services/vms/images/agents.ts): run the base agent, since naming the profile was refused as `agent_session.harness_missing` (cmux#51731).
  const base = cloudMachineAgent(harness) ?? cloudMachineAgent(family);
  if (base) return { family: base, harness: base, named: true };
  // An agent the machine lacks (Mac-only harness, amp) is never listed by the Cloud picker (cloudPickerEntries.ts); a send on it starts the default, not a refusal.
  return { family: CLOUD_DEFAULT_AGENT, harness: CLOUD_DEFAULT_AGENT, named: false };
}

/** Agents every Cloud machine carries (web/services/vms/images/agents.ts GUEST_AGENTS). */
export const CLOUD_MACHINE_AGENTS: ReadonlySet<string> = new Set(["claude", "codex", "opencode", "pi"]);

/** Cloud machine's agent for a harness id: itself if supported, the base agent for a Claude/Codex profile (`claude-sr2` → `claude`), else none. */
function cloudMachineAgent(value: string | undefined): string | undefined {
  if (!value) return undefined;
  const id = value.toLowerCase();
  if (CLOUD_MACHINE_AGENTS.has(id) || id === "gemini" || id === "grok") return id;
  if (id.startsWith("claude-") || id.startsWith("claude_")) return "claude";
  if (id.startsWith("codex-") || id.startsWith("codex_")) return "codex";
  return undefined;
}

/** The family's own menu whatever the harness reported (none yet: a New Tab before its chat starts), for a pick before the chat reports modes. None for unlisted harnesses. */
export function harnessFamilyMenu(
  family: string | undefined,
  harness: string | undefined,
): HarnessModeMenu | undefined {
  return familyMenu(family, harness);
}

/** Native label for a reported mode id, with a safe Full access fallback for older adapters. */
export function harnessModeName(family: string | undefined, harness: string | undefined, modeId: string): string {
  const menu = familyMenu(family, harness);
  if (menu) {
    const row = menuMeta(menu).rowById.get(modeId);
    if (row) return row.name;
  }
  if (modeId === "bypassPermissions") return "Bypass permissions";
  if (modeId === "agent-full-access") return "Full access";
  return "Full access";
}

function familyMenuOf(value: string | undefined): HarnessModeMenu | undefined {
  if (!value) return undefined;
  const first = value.charCodeAt(0);
  // Fast exit when first char is neither 'c' (99) nor 'C' (67).
  if (first !== 99 && first !== 67) return undefined;
  const id = value.toLowerCase();
  if (id === "claude" || id.startsWith("claude-") || id.startsWith("claude_")) return CLAUDE;
  if (id === "codex" || id.startsWith("codex-") || id.startsWith("codex_")) return CODEX;
  return undefined;
}

function familyMenu(family: string | undefined, harness: string | undefined): HarnessModeMenu | undefined {
  return familyMenuOf(family) ?? familyMenuOf(harness);
}

export type ReportedMode = { id: string; name: string; description?: string };
export type ShownMode = ReportedMode & { recommended?: boolean; icon?: ModeIconName };

function hasReportedId(reported: readonly ReportedMode[], id: string): boolean {
  for (let i = 0; i < reported.length; i += 1) {
    if (reported[i]!.id === id) return true;
  }
  return false;
}

/** Rows to show for what the harness reported: the family's own rows in its order and labels, then other reported modes as reported (`hidden` ones only while `current`, so the button can name them). */
export function shownModes(
  menu: HarnessModeMenu | undefined,
  reported: readonly ReportedMode[],
  current?: string,
): ShownMode[] {
  if (!menu) return reported.slice();
  const count = reported.length;
  if (count === 0) return [];
  const meta = menuMeta(menu);
  let reportedIds: Set<string> | undefined;
  if (count > 8) {
    reportedIds = new Set<string>();
    for (let i = 0; i < count; i += 1) reportedIds.add(reported[i]!.id);
  }
  const out: ShownMode[] = [];
  const rows = menu.rows;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (reportedIds !== undefined ? reportedIds.has(row.id) : hasReportedId(reported, row.id)) {
      const shown: ShownMode = {
        id: row.id,
        name: row.name,
        description: row.description,
      };
      if (row.recommended) shown.recommended = true;
      if (row.icon) shown.icon = row.icon;
      out.push(shown);
    }
  }
  const { rowIds, hiddenIds } = meta;
  for (let i = 0; i < count; i += 1) {
    const mode = reported[i]!;
    if (!rowIds.has(mode.id) && (!hiddenIds.has(mode.id) || mode.id === current)) {
      out.push(mode);
    }
  }
  return out;
}

/** Badge on the mode the harness recommends, as Claude Code's menu labels Auto. */
export const RECOMMENDED_BADGE: StringKey = "picker.modeRecommended";
