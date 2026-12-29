// One harness's permission modes for a chat that does not run on it yet, and the mode that chat
// starts in. Mode ids are a harness's own (Claude Code's `acceptEdits`, Antigravity's synthetic
// `full-access`, Codex's `agent-full-access`), so a mode is only ever named, listed or picked against
// the harness the next message runs on. The access chip and its menu both read this whenever that
// harness is not the one the shown session runs: a New Tab's pending chat (ComposerPickers
// `pendingAccessModes`), a harness switch before the new session attaches (harnessSwitch.ts), and a
// started chat holding another harness's model for its next message (forkHold.ts). A model pick of
// another harness re-derives both, and switching back finds the mode last picked there
// (newChatMode.ts), never the previous harness's.
import type { AcpmuxSnapshot } from "./model";
import { isPlan, unrestricted } from "./composerPickerModel";
import { harnessFamilyMenu, shownModes, type HarnessModeMenu, type ReportedMode, type ShownMode } from "./harnessModes";
import type { HarnessProfiles } from "./harnessProfiles";

type Catalog = AcpmuxSnapshot["catalog"];
type CatalogEntry = Catalog[number];
type ListedMode = { id: string; name?: string; description?: string };

const EMPTY_LISTED: readonly ListedMode[] = [];
const EMPTY_MODE_ROWS: HarnessModeRows = { reported: EMPTY_LISTED, listed: EMPTY_LISTED };

export type HarnessModeRows = {
  /// The harness family's own menu (labels, order, icons, heading), when it names any listed mode.
  menu?: HarnessModeMenu;
  /// The modes the harness reported: this pane's last session of it, else acpmux's harness row.
  reported: readonly ListedMode[];
  /// The modes a chat on the harness would list: `reported`, else the family menu's rows.
  listed: readonly ListedMode[];
};

function findCatalogEntry(catalog: Catalog, harness: string): CatalogEntry | undefined {
  for (let i = 0; i < catalog.length; i += 1) {
    const candidate = catalog[i]!;
    if (candidate.id === harness) return candidate;
  }
  return undefined;
}

function harnessModeRowsForEntry(
  harness: string,
  entry: CatalogEntry | undefined,
  profiles: Pick<HarnessProfiles, "get">,
): HarnessModeRows {
  const profile = profiles.get(harness);
  if ((profile?.modeless ?? entry?.modeless) === true) return EMPTY_MODE_ROWS;
  const known = profile?.modes?.availableModes ?? entry?.reportedModes ?? EMPTY_LISTED;
  const menu = harnessFamilyMenu(entry?.family, harness);
  const listed = known.length > 0 ? known : (menu?.rows ?? EMPTY_LISTED);
  return menu ? { menu, reported: known, listed } : { reported: known, listed };
}

/// The modes a new chat on `harness` lists before it reports its own: this pane's last session of the
/// harness, else acpmux's harness row (`reportedModes`: its startup probe or a chat it ran), else the
/// family's own menu (Claude Code's, Codex's). A modeless harness (Pi) lists none. `alsoNamed`: mode
/// ids that pick the family menu too (acpmux's start-mode answer).
export function harnessModeRows(
  harness: string | undefined,
  catalog: Catalog,
  profiles: Pick<HarnessProfiles, "get">,
  _alsoNamed: readonly string[] = [],
): HarnessModeRows {
  if (!harness) return EMPTY_MODE_ROWS;
  return harnessModeRowsForEntry(harness, findCatalogEntry(catalog, harness), profiles);
}

export type HarnessStartMode = { modeId: string; name?: string; borrowed?: boolean };

export type HarnessAccess = {
  menu?: HarnessModeMenu;
  /// The access menu's rows: the harness's permission modes (never Plan, its own toggle).
  modes: ShownMode[];
  /// The mode the chat starts in, a row of `modes`; none when nothing names one.
  current?: string;
};

function hasModeId(modes: readonly ShownMode[], id: string | undefined): boolean {
  if (!id) return false;
  for (let i = 0; i < modes.length; i += 1) {
    if (modes[i]!.id === id) return true;
  }
  return false;
}

/// The access chip for a chat about to start on `harness`: its rows (harnessModeRows) and the mode it
/// starts in, the first of `picked` (a pick held for this start), `remembered` (the mode last picked
/// for a new chat on this harness, newChatMode.ts), `start` (acpmux's start-mode answer), or — once
/// acpmux answered `null` (sets no start mode) — the harness's own start mode (`ownStartMode`).
/// Undefined when the harness lists no modes: no chip, never another harness's.
export function harnessAccess(
  harness: string | undefined,
  catalog: Catalog,
  profiles: Pick<HarnessProfiles, "get">,
  choice: {
    picked?: string;
    remembered?: string;
    start?: HarnessStartMode | null;
    fullAccessWarning?: string;
  },
): HarnessAccess | undefined {
  if (!harness) return undefined;
  const entry = findCatalogEntry(catalog, harness);
  const namedStart = choice.start && !choice.start.borrowed && choice.start.modeId ? choice.start : undefined;
  const startId = choice.start?.modeId || undefined;
  const { menu, listed } = harnessModeRowsForEntry(harness, entry, profiles);
  const namedStartId = namedStart?.modeId;
  const namedStartName = namedStart?.name;
  const reported: ReportedMode[] = [];
  for (let i = 0; i < listed.length; i += 1) {
    const mode = listed[i]!;
    if (isPlan(mode.id)) continue;
    const name = (mode.id === namedStartId && namedStartName) || mode.name || mode.id;
    if (mode.name === name) {
      reported.push(mode as ReportedMode);
    } else if (mode.description !== undefined) {
      reported.push({ id: mode.id, name, description: mode.description });
    } else {
      reported.push({ id: mode.id, name });
    }
  }
  const modes = shownModes(menu, reported, namedStartId);
  // If acpmux named a non-Plan start mode not yet in `listed` (e.g. a harness before its startup
  // probe or synthetic `full-access`), include it so the chip names the target harness's mode rather
  // than disappearing.
  if (namedStart && !isPlan(namedStart.modeId) && !hasModeId(modes, namedStart.modeId)) {
    let menuName: string | undefined;
    if (menu) {
      const rows = menu.rows;
      for (let i = 0; i < rows.length; i += 1) {
        if (rows[i]!.id === namedStart.modeId) {
          menuName = rows[i]!.name;
          break;
        }
      }
    }
    const prepend: ShownMode = {
      id: namedStart.modeId,
      name: menuName ?? namedStart.name ?? namedStart.modeId,
    };
    if (choice.fullAccessWarning && unrestricted(namedStart.modeId)) {
      prepend.description = choice.fullAccessWarning;
    }
    modes.unshift(prepend);
  }
  if (modes.length === 0) return undefined;
  const ownStart = choice.start === null ? entry?.ownStartMode : undefined;
  let current: string | undefined;
  if (hasModeId(modes, choice.picked)) current = choice.picked;
  else if (hasModeId(modes, choice.remembered)) current = choice.remembered;
  else if (hasModeId(modes, startId)) current = startId;
  else if (hasModeId(modes, ownStart)) current = ownStart;
  const out: HarnessAccess = { modes };
  if (menu) out.menu = menu;
  if (current) out.current = current;
  return out;
}
