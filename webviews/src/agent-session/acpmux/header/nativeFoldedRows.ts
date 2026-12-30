import type { ChatMenuChild, ChatMenuItem } from "./chatHeaderToolsModel";
import { HEADER_ACTIONS } from "./headerActions";
import { HEADER_SYMBOLS } from "./headerSymbols";
import type { HeaderQuickTool } from "./headerQuickTools";
import { dispatchNativeRowTool, type NativeRowMenuItem, type RowToolBinding } from "./nativeRowTools";

/// A tool's web icon from its native symbol ("globe" draws `browser`); a cmux pack name ("view.list.short") is
/// already one.
const ICON_FOR_SYMBOL = new Map(Object.entries(HEADER_SYMBOLS).map(([icon, symbol]) => [symbol, icon]));

/// The native row's buttons a narrow pane folded into "..." (Leo 2026-12-14: "what if we had the terminal/browser
/// icon, maybe even session info, gradually shrink into the ellipsis at narrower widths?"), as its first rows: the
/// same icon and label as the button, in the row's order, and picking one runs what a press of the button runs. A
/// tool with a click menu (Needs You, the pull request) lists that menu as its submenu.
export function nativeFoldedRows(
  folded: readonly string[],
  bindings: () => readonly RowToolBinding[],
  quick: readonly HeaderQuickTool[] = [],
): ChatMenuItem[] {
  if (folded.length === 0) return [];
  const tools = bindings();
  const toolById = new Map<string, RowToolBinding["tool"]>();
  for (let i = 0; i < tools.length; i += 1) {
    const tool = tools[i]!.tool;
    if (!toolById.has(tool.id)) toolById.set(tool.id, tool);
  }
  const quickById = quick.length > 0 ? new Map<string, HeaderQuickTool>() : undefined;
  if (quickById) {
    for (let i = 0; i < quick.length; i += 1) {
      const candidate = quick[i]!;
      if (!quickById.has(candidate.id)) quickById.set(candidate.id, candidate);
    }
  }
  const run = (id: string, menuItemId?: string) =>
    dispatchNativeRowTool(menuItemId ? { id, menuItemId } : { id }, bindings());
  const out: ChatMenuItem[] = [];
  for (let i = 0; i < folded.length; i += 1) {
    const id = folded[i]!;
    if (id === "chat-menu") continue;
    const tool = toolById.get(id);
    if (!tool) continue;
    const shown = quickById?.get(id);
    const shortcutAction = (HEADER_ACTIONS as Record<string, string | undefined>)[id];
    let children: ChatMenuChild[] | undefined;
    if (tool.menu?.length) {
      children = [];
      appendChildRows(id, tool.menu, run, children);
    }
    const label = shown?.label ?? tool.label;
    const icon = shown?.icon ?? ICON_FOR_SYMBOL.get(tool.symbol) ?? tool.symbol;
    const row: ChatMenuItem = children
      ? { key: `folded-${id}`, label, icon, disabled: !tool.enabled, children }
      : { key: `folded-${id}`, label, icon, disabled: !tool.enabled, onSelect: () => run(id) };
    if (shortcutAction) row.shortcutAction = shortcutAction;
    out.push(row);
  }
  return out;
}

const NOOP_SELECT = () => undefined;

function appendChildRows(
  id: string,
  items: readonly NativeRowMenuItem[],
  run: (id: string, menuItemId?: string) => void,
  out: ChatMenuChild[],
): void {
  // A submenu row holds one level: a nested group (e.g. a Needs you ask) keeps its label as a
  // disabled header row above its actions so multiple asks remain distinguishable.
  for (let index = 0; index < items.length; index += 1) {
    const item = items[index]!;
    if (item.children?.length) {
      out.push({
        key: `folded-${id}-${item.id}-header`,
        label: item.label,
        disabled: true,
        separatorBefore: index > 0 || item.separatorBefore,
        onSelect: NOOP_SELECT,
      });
      appendChildRows(id, item.children, run, out);
    } else {
      const child: ChatMenuChild = {
        key: `folded-${id}-${item.id}`,
        label: item.label,
        disabled: !item.enabled,
        separatorBefore: item.separatorBefore,
        onSelect: () => {
          if (item.url) window.open(item.url, "_blank", "noopener");
          run(id, item.id);
        },
      };
      if (item.checked !== undefined) child.checked = item.checked;
      out.push(child);
    }
  }
}
