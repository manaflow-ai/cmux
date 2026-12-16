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
  const tools = bindings();
  const run = (id: string, menuItemId?: string) =>
    dispatchNativeRowTool(menuItemId ? { id, menuItemId } : { id }, bindings());
  return folded.flatMap((id): ChatMenuItem[] => {
    const tool = tools.find((binding) => binding.tool.id === id)?.tool;
    if (!tool || id === "chat-menu") return [];
    const shown = quick.find((candidate) => candidate.id === id);
    const shortcutAction = (HEADER_ACTIONS as Record<string, string | undefined>)[id];
    const children = tool.menu?.length ? childRows(id, tool.menu, run) : undefined;
    return [
      {
        key: `folded-${id}`,
        label: shown?.label ?? tool.label,
        icon: shown?.icon ?? ICON_FOR_SYMBOL.get(tool.symbol) ?? tool.symbol,
        ...(shortcutAction ? { shortcutAction } : {}),
        disabled: !tool.enabled,
        ...(children ? { children } : { onSelect: () => run(id) }),
      },
    ];
  });
}

function childRows(
  id: string,
  items: readonly NativeRowMenuItem[],
  run: (id: string, menuItemId?: string) => void,
): ChatMenuChild[] {
  // A submenu row holds one level: a nested group (e.g. a Needs you ask) keeps its label as a
  // disabled header row above its actions so multiple asks remain distinguishable.
  return items.flatMap((item, index) =>
    item.children?.length
      ? [
          {
            key: `folded-${id}-${item.id}-header`,
            label: item.label,
            disabled: true,
            separatorBefore: index > 0 || item.separatorBefore,
            onSelect: () => undefined,
          },
          ...childRows(id, item.children, run),
        ]
      : [
          {
            key: `folded-${id}-${item.id}`,
            label: item.label,
            disabled: !item.enabled,
            separatorBefore: item.separatorBefore,
            ...(item.checked === undefined ? {} : { checked: item.checked }),
            onSelect: () => {
              if (item.url) window.open(item.url, "_blank", "noopener");
              run(id, item.id);
            },
          },
        ],
  );
}
