import { createContext } from "react";
import { agentName } from "./agents";
import { harnessCatalogCache } from "./catalog";
import { shortModelName } from "./composerPickerModel";
import { isDefaultChoice, modelIdName } from "./defaultChoice";
import { translate } from "./i18n";
import type { AcpmuxSnapshot, ModelSwitch, ModelSwitchSide } from "./model";

// A model switch's names (conversation/ModelSwitchLine.tsx, direct.ts `forked`): each side names its
// harness as the model menu's tab does ("Claude Code") and its model as the menu's row does, less the
// vendor word the harness already says ("Opus 5.5"). A side with no known model names its harness only.
// The line shows the model after the harness's mark ("Opus 5.5"); its words (Find, Copy, assistive tech)
// keep the harness, which the mark does not say there.

type Catalog = AcpmuxSnapshot["catalog"];

/// The pane's live catalog (App.tsx `useHarnessCatalog`), so a switch line names what the model menu
/// names. Undefined outside the pane (a gallery frame): the cached catalog stands in.
export const ModelSwitchCatalog = createContext<Catalog | undefined>(undefined);

type ModelSwitchLabel = { harness: string; model?: string };

/// `side`'s harness and model names in `catalog` (the pane's cached catalog by default).
function modelSwitchSideLabel(side: ModelSwitchSide, catalog: Catalog | undefined = cachedCatalog()): ModelSwitchLabel {
  const entry = catalog?.find((candidate) => candidate.id === side.harness);
  const harness = agentName(side.harness, entry?.name);
  const id = side.model?.trim();
  if (!id || isDefaultChoice({ id })) return { harness };
  const known = entry?.models.find((model) => model.id === id);
  const name = known?.name?.trim() || modelIdName(id, translate);
  return { harness, model: shortModelName(name, known?.shortName, harness) ?? name };
}

/// One side as words: "Claude Code · Opus 5.5", or "Antigravity".
export function modelSwitchSideName(side: ModelSwitchSide, catalog?: Catalog): string {
  const label = modelSwitchSideLabel(side, catalog);
  return label.model ? `${label.harness} · ${label.model}` : label.harness;
}

/// One side as the line shows it after the harness's mark: its model ("Opus 5.5"), or its harness
/// ("Antigravity") when the model is not known. The hover title is the whole side ("Claude Code · Opus 5.5"),
/// so it names the harness and a cut-off model in full.
export function modelSwitchSideDisplay(side: ModelSwitchSide, catalog?: Catalog): { name: string; title: string } {
  const label = modelSwitchSideLabel(side, catalog);
  return {
    name: label.model ?? label.harness,
    title: label.model ? `${label.harness} · ${label.model}` : label.harness,
  };
}

/// Both sides' names, for the line's words (Find, Copy, assistive tech).
export function modelSwitchNames(change: ModelSwitch, catalog?: Catalog): { from: string; to: string } {
  return { from: modelSwitchSideName(change.from, catalog), to: modelSwitchSideName(change.to, catalog) };
}

function cachedCatalog(): Catalog | undefined {
  try {
    return harnessCatalogCache.read()?.catalog;
  } catch {
    return undefined;
  }
}
