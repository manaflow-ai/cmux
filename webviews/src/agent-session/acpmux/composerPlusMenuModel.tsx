import type React from "react";
import { AtIcon, BuildIcon, PaperclipIcon, PlanIcon, SearchIcon, SlashIcon } from "./ComposerPickers";
import { type Choice } from "./composerPickerModel";
import { composerPlusSections, type ComposerPlusEntry, type ComposerPlusSection } from "./composerPlusRegistry";
import { Icon } from "./icons/Icon";
import { composerPlusCommands } from "./composerPlusCommands.experiment";

export function composerActionIcon(entry: ComposerPlusEntry, planning: boolean): React.ReactNode {
  if (entry.id === "add.files") return <PaperclipIcon />;
  if (entry.id === "add.mention") return <AtIcon />;
  if (entry.id === "add.commands") return <SlashIcon />;
  // icon-scale-allow: the composer's own 18 glyph set (design/grid.md)
  if (entry.id === "files.search") return <SearchIcon size={18} />;
  if (entry.id.startsWith("add.mode.")) return planning ? <BuildIcon /> : <PlanIcon />;
  // icon-scale-allow: the composer's own 18 glyph set (design/grid.md)
  return <Icon name={entry.icon} size={18} />;
}

/** The verb Return carries out on a + menu row, shown beside the Return keycap on the highlighted row. */
export type ComposerPlusReturnVerb = "attach" | "insert" | "open" | "switch" | "search" | "run";

export function composerPlusReturnVerb(entry: ComposerPlusEntry): ComposerPlusReturnVerb {
  if (entry.section === "attach") return "attach";
  // Goal and a recent command write the command over the draft; @ starts a mention in it.
  if (entry.action.kind === "slash" || entry.id === "add.mention") return "insert";
  if (entry.id.startsWith("add.mode.")) return "switch";
  if (entry.id === "add.commands" || entry.section === "sessions" || entry.section === "tabs") return "open";
  if (entry.section === "files") return "search";
  return "run";
}

export type ComposerPlusCommandsArm = keyof typeof composerPlusCommands.arms;

/** The commands group as the arm draws it: recents then the row (shipped), the row first, or the row alone. */
function arrangeCommands(rows: ComposerPlusEntry[], arm: ComposerPlusCommandsArm): ComposerPlusEntry[] {
  const recents: ComposerPlusEntry[] = [];
  const row: ComposerPlusEntry[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const entry = rows[i]!;
    if (entry.id === "add.commands") row.push(entry);
    else recents.push(entry);
  }
  if (arm === "row-only") return row.length ? row : recents;
  return arm === "row-then-recents" ? row.concat(recents) : recents.concat(row);
}

/** The groups the menu draws, in COMPOSER_PLUS_SECTIONS order, empty ones left out. */
export function composerPlusMenuSections(
  entries: readonly ComposerPlusEntry[],
  planning = false,
  arm: ComposerPlusCommandsArm = composerPlusCommands.defaultArm,
  /// Toggle Plan Mode's keycaps, shown on the Plan/Build row (unset: no key bound).
  planShortcut?: string,
): { section: ComposerPlusSection; entries: ComposerPlusEntry[]; choices: Choice[] }[] {
  const out: { section: ComposerPlusSection; entries: ComposerPlusEntry[]; choices: Choice[] }[] = [];
  for (const [section, all] of composerPlusSections(entries)) {
    const rows = section === "commands" ? arrangeCommands(all, arm) : all;
    if (rows.length === 0) continue;
    const choices: Choice[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const entry = rows[i]!;
      const desc = entry.description.trim();
      const choice: Choice = {
        id: entry.id,
        name: entry.name,
        // A description that only repeats the title (Goal) is left out.
        description: desc && desc !== entry.name.trim() ? entry.description : undefined,
        icon: composerActionIcon(entry, planning),
      };
      if (entry.id === "add.mention") choice.hint = "@";
      else if (entry.id === "add.commands") choice.hint = "/";
      else if (planShortcut && entry.id.startsWith("add.mode.")) choice.hint = planShortcut;
      choices.push(choice);
    }
    out.push({ section, entries: rows, choices });
  }
  return out;
}
