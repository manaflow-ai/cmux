// The editor's right-click menu is the app's standard macOS menu (ui/nativeMenu.ts; Lawrence
// 2026-10-23: "we don't want ANYTHING custom besides the icons"), not Monaco's page-drawn one. Its
// rows are the Monaco actions Monaco's own menu shows here (the page registers no language
// providers, so no Go to Definition or Format): Change All Occurrences, Cut, Copy, Paste and the
// Command Palette, each run by Monaco. Without a host (the dev loop) Monaco's menu stays.
import type * as monaco from "monaco-editor/editor/editor.api.js";
import { nativeMenu, pickedId, type NativeMenuRow } from "../../ui/nativeMenu";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { MONACO_QUICK_COMMAND } from "./keys";

/** Monaco's context menu groups, in its order. */
export const EDITOR_MENU_GROUPS: readonly (readonly string[])[] = [
  ["editor.action.changeAll"],
  ["editor.action.clipboardCutAction", "editor.action.clipboardCopyAction", "editor.action.clipboardPasteAction"],
  [MONACO_QUICK_COMMAND],
];

const SYMBOLS: Readonly<Record<string, string>> = {
  "editor.action.changeAll": "pencil",
  "editor.action.clipboardCutAction": "scissors",
  "editor.action.clipboardCopyAction": "doc.on.doc",
  "editor.action.clipboardPasteAction": "doc.on.clipboard",
  [MONACO_QUICK_COMMAND]: "command",
};

/** The menu's rows: each supported action with its Monaco label, a separator between groups. */
export function editorMenuRows(editor: Pick<monaco.editor.ICodeEditor, "getAction">): NativeMenuRow[] {
  const rows: NativeMenuRow[] = [];
  for (let g = 0; g < EDITOR_MENU_GROUPS.length; g += 1) {
    const group = EDITOR_MENU_GROUPS[g]!;
    let addedInGroup = false;
    for (let i = 0; i < group.length; i += 1) {
      const action = editor.getAction(group[i]!);
      if (!action?.isSupported()) continue;
      if (!addedInGroup) {
        if (rows.length > 0) rows.push({ id: `separator:${action.id}`, label: "", separator: true });
        addedInGroup = true;
      }
      rows.push({ id: action.id, label: action.label, symbol: SYMBOLS[action.id] });
    }
  }
  return rows;
}

/**
 * Opens the app's menu on a right-click in the editor, before Monaco sees it. As Monaco does, a
 * right-click outside the selection moves the caret there first. Hibernates the capture listener
 * while `container.ownerDocument` is hidden.
 *
 * `commands`: rows the page replaces in Monaco's command registry (the Command Palette is the app's
 * palette, view.ts). Monaco's own menu runs a row through that registry; `getAction(id).run()` runs
 * Monaco's original action and would skip the replacement, so a replaced row runs its command here.
 */
export function installNativeEditorMenu(
  editor: monaco.editor.ICodeEditor,
  container: HTMLElement,
  commands: Readonly<Record<string, () => void>> = {},
): { dispose(): void } {
  const doc = container.ownerDocument;
  const open = (event: MouseEvent) => {
    const native = nativeMenu();
    if (!native) return;
    const rows = editorMenuRows(editor);
    if (rows.length === 0) return;
    event.preventDefault();
    event.stopPropagation();
    const position = editor.getTargetAtClientPoint(event.clientX, event.clientY)?.position;
    const selection = editor.getSelection();
    if (position && !selection?.containsPosition(position)) editor.setPosition(position);
    editor.focus();
    native({ items: rows, point: { x: event.clientX, y: event.clientY } }).then(
      (reply) => {
        const id = pickedId(reply);
        editor.focus();
        if (!id) return;
        const command = commands[id];
        if (command) command();
        else void editor.getAction(id)?.run();
      },
      () => undefined,
    );
  };
  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    container.addEventListener("contextmenu", open, true);
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    container.removeEventListener("contextmenu", open, true);
  };
  if (!isPageHidden(doc)) attach();
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
  return {
    dispose: () => {
      stopVisibility();
      detach();
    },
  };
}
