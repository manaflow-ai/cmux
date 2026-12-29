import { useEffect, useSyncExternalStore } from "react";
import catalog from "./iconCatalog.json";
import {
  harnessSymbolHostSnapshot,
  harnessSymbolsSnapshot,
  loadHarnessSymbol,
  subscribeHarnessIcons,
} from "../../shared/harnessIcons";
import { Icon } from "./Icon";

// Use the native catalog for gallery fallbacks and the same overrides as the palette.
function buildOverrides(): ReadonlyMap<string, string> {
  const map = new Map<string, string>();
  for (let i = 0; i < catalog.icons.length; i += 1) {
    const entry = catalog.icons[i]!;
    const list = entry.overrides;
    if (!list) continue;
    for (let j = 0; j < list.length; j += 1) map.set(list[j]!, entry.name);
  }
  return map;
}
const overrides = buildOverrides();
function buildAliases(): ReadonlyMap<string, string> {
  const map = new Map<string, string>();
  for (const entry of catalog.icons) {
    if (!("alias" in entry && entry.alias === false) && !map.has(entry.sf)) map.set(entry.sf, entry.name);
  }
  return map;
}
const aliases = buildAliases();

/// An action's SF Symbol as a row icon. A symbol the cmux pack draws (an override or the pack icon
/// for that symbol) is the pack's own SVG, the same art and padding as the rows' other icons; the
/// host's image of it (drawn edge to edge) read bigger beside them (Lucas 2026-11-18: two search
/// icons, two sizes). Only a symbol the pack lacks asks the host for its image.
export function CommandGlyph({ symbol = "command" }: { symbol?: string }) {
  const symbols = useSyncExternalStore(subscribeHarnessIcons, harnessSymbolsSnapshot, harnessSymbolsSnapshot);
  const revision = useSyncExternalStore(subscribeHarnessIcons, harnessSymbolHostSnapshot, harnessSymbolHostSnapshot);
  const pack = overrides.get(symbol) ?? aliases.get(symbol);
  useEffect(() => {
    if (!pack) loadHarnessSymbol(symbol);
  }, [symbol, pack, revision]);
  const src = symbols.get(symbol);
  if (!pack && src)
    return <span className="nt-command-symbol" data-symbol={symbol} style={{ maskImage: `url("${src}")` }} />;
  return <Icon name={pack ?? "composer.command"} size={14} />;
}
