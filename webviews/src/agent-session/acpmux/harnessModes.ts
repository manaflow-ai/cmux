// Mode names and descriptions are interface labels, translated like every other menu row: the rows keep each harness's
// own English wording, order and ids, and `modeText` shows that wording in the pane's language (harnessMode.* keys).
// A label a harness reports that is not in `MODE_TEXT_KEYS` (a new harness's own mode) shows as reported.
// The mode menu lists the harness's OWN modes, labels, descriptions and order (Leo 2026-10-21: "WHY ARE YOU HALLUCINATING THINGS?"). acpmux and the Codex bridge report mode ids; unlisted harnesses show what they report.

import { translate, type StringKey } from "./i18n";

/** The pane's key for each mode label and description the harnesses use (exact English). */
const MODE_TEXT_KEYS: Readonly<Record<string, StringKey>> = {
  Auto: "harnessMode.name.auto",
  Manual: "harnessMode.name.manual",
  "Accept edits": "harnessMode.name.acceptEdits",
  Plan: "harnessMode.name.plan",
  "Bypass permissions": "harnessMode.name.bypassPermissions",
  "Ask for approval": "harnessMode.name.askForApproval",
  "Approve for me": "harnessMode.name.approveForMe",
  "Full access": "harnessMode.name.fullAccess",
  Ask: "harnessMode.name.ask",
  Default: "harnessMode.name.default",
  "Read Only": "harnessMode.name.readOnly",
  "Read-only": "harnessMode.name.readOnly",
  Agent: "harnessMode.name.agent",
  "Agent (full access)": "harnessMode.name.agentFullAccess",
  "Claude handles permission decisions": "harnessMode.description.claudeAuto",
  "Always ask before making changes": "harnessMode.description.alwaysAsk",
  "Automatically accept all file edits": "harnessMode.description.acceptEdits",
  "Create a plan before making changes": "harnessMode.description.planFirst",
  "Accepts all permissions": "harnessMode.description.acceptsAll",
  "Always ask to edit external files and use the internet": "harnessMode.description.codexAsk",
  "Only ask for actions detected as potentially unsafe": "harnessMode.description.codexAutoReview",
  "Unrestricted access to the internet and any file on your computer": "harnessMode.description.codexFullAccess",
  "Run actions without asking.": "harnessMode.description.runWithoutAsking",
  "Edits and runs anything without asking": "harnessMode.description.editsAnything",
};

/** A mode label or description in the pane's language: its translation when it is one the harnesses use, else as written. */
export function modeText(english: string, t: (key: StringKey) => string = (key) => translate(key)): string {
  const key = MODE_TEXT_KEYS[english];
  return key ? t(key) : english;
}

/** A menu row whose name and description read in the pane's language each time they are read. */
const MODE_ENGLISH = new WeakMap<HarnessModeRow, { name: string; description: string }>();

function row(id: string, name: string, description: string, extra: Partial<HarnessModeRow> = {}): HarnessModeRow {
  const made: HarnessModeRow = {
    id,
    get name() {
      return modeText(name);
    },
    get description() {
      return modeText(description);
    },
    ...extra,
  };
  MODE_ENGLISH.set(made, { name, description });
  return made;
}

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
// l10n-exempt: the rows' names and descriptions are English sources; modeText() shows them in the pane's language.
const CLAUDE: HarnessModeMenu = {
  numbered: true,
  rows: [
    row("auto", "Auto", "Claude handles permission decisions", { recommended: true }),
    row("default", "Manual", "Always ask before making changes"),
    row("acceptEdits", "Accept edits", "Automatically accept all file edits"),
    row("plan", "Plan", "Create a plan before making changes"),
    row("bypassPermissions", "Bypass permissions", "Accepts all permissions"),
  ],
  hidden: [],
  highest: "bypassPermissions",
  remoteStart: { id: "default" },
  // Lawrence 2026-11-20: "we need to support auto mode for cloud mode for claude harness": a pick.
  // 2026-12-02: "for the cloud chats, give all permissions please": the start stays in Bypass permissions.
  cloudPickable: "auto",
};

/** Codex's approval menu. Bridge (cmux-codex-acp `config.rs` `MODES`) runs Codex's default as `agent`, full access as `agent-full-access`; Approve for me shows once reported as `auto-review`. Bridge `ask` and `read-only` are acpmux policy modes, not Codex's menu. */
// l10n-exempt: the rows' names and descriptions are English sources; modeText() shows them in the pane's language.
const CODEX: HarnessModeMenu = {
  heading: "picker.codexApprovalHeading",
  numbered: false,
  rows: [
    row("agent", "Ask for approval", "Always ask to edit external files and use the internet", { icon: "hand" }),
    row("auto-review", "Approve for me", "Only ask for actions detected as potentially unsafe", {
      icon: "terminal-shield",
    }),

    row("agent-full-access", "Full access", "Unrestricted access to the internet and any file on your computer", {
      icon: "shield-alert",
    }),
  ],
  hidden: ["ask", "read-only"],
  highest: "agent-full-access",
  // cmux-codex-acp `config.rs` `MODES` names it "Ask".
  remoteStart: { id: "ask", name: "Ask" },
};

/** The family's own menu (by acpmux family, else harness id: a second Claude account's profile is `claude-…`), when the harness reports at least one of its modes. Adapters reporting other ids show what they report. */
export function harnessModeMenu(
  family: string | undefined,
  harness: string | undefined,
  reported: readonly string[],
): HarnessModeMenu | undefined {
  const menu = familyMenu(family, harness);
  return menu?.rows.some((row) => reported.includes(row.id)) ? menu : undefined;
}

/** Family's highest permission level (Claude's Bypass permissions, Codex's Full access): the mode to show and start in when nothing chose one (Leo 2026-10-23: "if you don't know what to switch to, typically just switch to the highest permission level"). None for unlisted harnesses. */
export function highestMode(family: string | undefined, harness: string | undefined): HarnessModeRow | undefined {
  const menu = familyMenu(family, harness);
  return menu?.rows.find((row) => row.id === menu.highest);
}

/** Asking mode a new chat starts in on a Cloud machine when it asks (`remoteStart`), named as the harness's menu names it. None for unlisted harnesses: the machine decides and the chip shows its generic label. */
export function remoteStartMode(
  family: string | undefined,
  harness: string | undefined,
): { id: string; name: string } | undefined {
  const menu = familyMenu(family, harness);
  if (!menu) return undefined;
  const { id, name } = menu.remoteStart;
  return { id, name: menu.rows.find((row) => row.id === id)?.name ?? (name ? modeText(name) : id) };
}

/** acpmux's full-access mode ids (`FULL_ACCESS_MODES`, hub/start_mode.rs): a start-mode answer in one means new chats start in full access. */
const FULL_ACCESS_MODE_IDS: ReadonlySet<string> = new Set([
  "bypassPermissions",
  "agent-full-access",
  "full-access",
  "yolo",
]);

/** Mode a new chat starts in on the person's own Cloud machine when none was picked: the person's start level, carried by the start (`permission_mode`, cmux-tui agent_session_start.rs `start_policy`) and answered by this Mac's acpmux (`level`; `null`: none set; `undefined`: no answer yet). Full access, the default, gives the family's highest mode (Claude's Bypass permissions; 2026-12-02: "for the cloud chats, give all permissions please"), also before any answer or when acpmux has none for that agent. A level that asks gives [`remoteStartMode`]. None for unlisted harnesses. */
export function cloudStartMode(
  family: string | undefined,
  harness: string | undefined,
  level: { modeId: string } | null | undefined,
): { id: string; name: string } | undefined {
  const asking = remoteStartMode(family, harness);
  const highest = highestMode(family, harness);
  if (!asking || !highest) return asking;
  if (level?.modeId && !FULL_ACCESS_MODE_IDS.has(level.modeId)) return asking;
  return { id: highest.id, name: highest.name };
}

/** Modes a Cloud start can be picked into: asking mode, `cloudPickable` (Claude's Auto) and highest level. Other non-asking modes (Accept edits) need the person's own proof, which a Cloud start does not carry. None for unlisted harnesses. */
export function cloudPickableModes(family: string | undefined, harness: string | undefined): string[] | undefined {
  const menu = familyMenu(family, harness);
  if (!menu) return undefined;
  return [menu.remoteStart.id, menu.cloudPickable, menu.highest].filter((id): id is string => id !== undefined);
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
  const id = (family ?? harness ?? "").toLowerCase();
  // No harness yet (none installed, or still listing): the send names none.
  if (!id || id === UNII || (harness ?? "").toLowerCase() === UNII)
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
  const id = (value ?? "").toLowerCase();
  if (CLOUD_MACHINE_AGENTS.has(id) || id === "gemini" || id === "grok") return id;
  for (const base of ["claude", "codex"]) if (id.startsWith(`${base}-`) || id.startsWith(`${base}_`)) return base;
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
  const row = familyMenu(family, harness)?.rows.find((candidate) => candidate.id === modeId);
  if (row) return row.name;
  if (modeId === "bypassPermissions") return modeText("Bypass permissions");
  return modeText("Full access");
}

function familyMenu(family: string | undefined, harness: string | undefined): HarnessModeMenu | undefined {
  const of = (value: string | undefined) => {
    const id = (value ?? "").toLowerCase();
    if (id === "claude" || id.startsWith("claude-") || id.startsWith("claude_")) return CLAUDE;
    if (id === "codex" || id.startsWith("codex-") || id.startsWith("codex_")) return CODEX;
    return undefined;
  };
  return of(family) ?? of(harness);
}

export type ReportedMode = { id: string; name: string; description?: string };
export type ShownMode = ReportedMode & { recommended?: boolean; icon?: ModeIconName };

/** Rows to show for what the harness reported: the family's own rows in its order and labels, then other reported modes as reported (`hidden` ones only while `current`, so the button can name them). */
export function shownModes(
  menu: HarnessModeMenu | undefined,
  reported: readonly ReportedMode[],
  current?: string,
  t?: (key: StringKey) => string,
): ShownMode[] {
  // A reported label the harnesses share (Full access, Plan) reads in the pane's language; a harness's own new
  // label shows as reported. `t` is the render's translator, so a language change shows the new labels at once.
  const localized = (mode: ReportedMode): ReportedMode => ({
    ...mode,
    name: modeText(mode.name, t),
    ...(mode.description ? { description: modeText(mode.description, t) } : {}),
  });
  if (!menu) return reported.map(localized);
  const ids = new Set(reported.map((mode) => mode.id));
  const own: ShownMode[] = menu.rows
    .filter((row) => ids.has(row.id))
    .map((row) => ({
      id: row.id,
      name: t ? modeText(MODE_ENGLISH.get(row)?.name ?? row.name, t) : row.name,
      description: t ? modeText(MODE_ENGLISH.get(row)?.description ?? row.description, t) : row.description,
      ...(row.recommended ? { recommended: true } : {}),
      ...(row.icon ? { icon: row.icon } : {}),
    }));
  const known = new Set(menu.rows.map((row) => row.id));
  const rest = reported.filter(
    (mode) => !known.has(mode.id) && (!menu.hidden.includes(mode.id) || mode.id === current),
  );
  return [...own, ...rest.map(localized)];
}

/** Badge on the mode the harness recommends, as Claude Code's menu labels Auto. */
export const RECOMMENDED_BADGE: StringKey = "picker.modeRecommended";
