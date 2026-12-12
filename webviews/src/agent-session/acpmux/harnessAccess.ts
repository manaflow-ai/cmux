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
import { harnessFamilyMenu, harnessModeMenu, shownModes, type HarnessModeMenu, type ShownMode } from "./harnessModes";
import type { HarnessProfiles } from "./harnessProfiles";

type Catalog = AcpmuxSnapshot["catalog"];
type ListedMode = { id: string; name?: string; description?: string };

export type HarnessModeRows = {
  /// The harness family's own menu (labels, order, icons, heading), when it names any listed mode.
  menu?: HarnessModeMenu;
  /// The modes the harness reported: this pane's last session of it, else acpmux's harness row.
  reported: readonly ListedMode[];
  /// The modes a chat on the harness would list: `reported`, else the family menu's rows.
  listed: readonly ListedMode[];
};

/// The modes a new chat on `harness` lists before it reports its own: this pane's last session of the
/// harness, else acpmux's harness row (`reportedModes`: its startup probe or a chat it ran), else the
/// family's own menu (Claude Code's, Codex's). A modeless harness (Pi) lists none. `alsoNamed`: mode
/// ids that pick the family menu too (acpmux's start-mode answer).
export function harnessModeRows(
  harness: string | undefined,
  catalog: Catalog,
  profiles: Pick<HarnessProfiles, "get">,
  alsoNamed: readonly string[] = [],
): HarnessModeRows {
  if (!harness) return { reported: [], listed: [] };
  const entry = catalog.find((candidate) => candidate.id === harness);
  const profile = profiles.get(harness);
  if ((profile?.modeless ?? entry?.modeless) === true) return { reported: [], listed: [] };
  const known = profile?.modes?.availableModes ?? entry?.reportedModes ?? [];
  const menu =
    harnessModeMenu(entry?.family, harness, [...known.map((mode) => mode.id), ...alsoNamed]) ??
    harnessFamilyMenu(entry?.family, harness);
  return { ...(menu ? { menu } : {}), reported: known, listed: known.length > 0 ? known : (menu?.rows ?? []) };
}

export type HarnessStartMode = { modeId: string; name?: string; borrowed?: boolean };

export type HarnessAccess = {
  menu?: HarnessModeMenu;
  /// The access menu's rows: the harness's permission modes (never Plan, its own toggle).
  modes: ShownMode[];
  /// The mode the chat starts in, a row of `modes`; none when nothing names one.
  current?: string;
};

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
  const entry = catalog.find((candidate) => candidate.id === harness);
  const namedStart = choice.start && !choice.start.borrowed && choice.start.modeId ? choice.start : undefined;
  const startId = choice.start?.modeId || undefined;
  const { menu, listed } = harnessModeRows(harness, catalog, profiles, namedStart ? [namedStart.modeId] : []);
  const shown = shownModes(
    menu,
    listed
      .filter((mode) => !isPlan(mode.id))
      .map((mode) => ({
        ...mode,
        name: (mode.id === namedStart?.modeId && namedStart.name) || mode.name || mode.id,
      })),
    namedStart?.modeId,
  );
  // If acpmux named a non-Plan start mode not yet in `listed` (e.g. a harness before its startup
  // probe or synthetic `full-access`), include it so the chip names the target harness's mode rather
  // than disappearing.
  const modes: ShownMode[] =
    namedStart && !isPlan(namedStart.modeId) && !shown.some((mode) => mode.id === namedStart.modeId)
      ? [
          {
            id: namedStart.modeId,
            name: menu?.rows.find((row) => row.id === namedStart.modeId)?.name ?? namedStart.name ?? namedStart.modeId,
            ...(choice.fullAccessWarning && unrestricted(namedStart.modeId)
              ? { description: choice.fullAccessWarning }
              : {}),
          },
          ...shown,
        ]
      : shown;
  if (modes.length === 0) return undefined;
  const lists = (id: string | undefined): id is string => !!id && modes.some((mode) => mode.id === id);
  const ownStart = choice.start === null ? entry?.ownStartMode : undefined;
  const current = [choice.picked, choice.remembered, startId, ownStart].find(lists);
  return { ...(menu ? { menu } : {}), modes, ...(current ? { current } : {}) };
}
