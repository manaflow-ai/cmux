// The rest of an inline completion drawn after the caret, dimmed ("gm" shows "gm" then "ail.com"),
// as an address bar shows it. The text is no part of the document: a widget at the end of the last
// line, drawn only while the caret is there with nothing selected. Tab, → or End take it (the page's
// keys); Backspace drops it (newtab/NewTabScreen.tsx).
import { Plugin, PluginKey, type EditorState } from "@milkdown/kit/prose/state";
import { Decoration, DecorationSet } from "@milkdown/kit/prose/view";
import { useLayoutEffect, useState } from "react";

const ghostKey = new PluginKey<string>("acpmux-ghost-text");

/// The suffix the page wants drawn: set from React, read by the plugin.
export type GhostSource = {
  get(): string;
  set(suffix: string): void;
  subscribe(listener: () => void): () => void;
};

export function ghostSource(): GhostSource {
  let suffix = "";
  const listeners = new Set<() => void>();
  return {
    get: () => suffix,
    set(next) {
      if (next === suffix) return;
      suffix = next;
      for (const listener of listeners) listener();
    },
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
}

/// Where the ghost stands: the end of the last textblock, when the caret is there.
function ghostAt(state: EditorState): number | undefined {
  const { selection, doc } = state;
  if (!selection.empty) return undefined;
  const end = doc.content.size - 1;
  if (end < 0 || selection.head !== end) return undefined;
  return end;
}

/// Draws `source`'s suffix after the caret. One plugin per field.
export function ghostTextPlugin(source: GhostSource): Plugin {
  return new Plugin({
    key: ghostKey,
    state: {
      init: () => source.get(),
      // A typed key clears it at once; the page sets the next one after it ranks the new text.
      apply: (tr, value) => {
        const meta = tr.getMeta(ghostKey) as string | undefined;
        return meta !== undefined ? meta : tr.docChanged ? "" : value;
      },
    },
    view: (view) => {
      const stop = source.subscribe(() => {
        if (!view.isDestroyed) view.dispatch(view.state.tr.setMeta(ghostKey, source.get()).setMeta("addToHistory", false));
      });
      return { destroy: stop };
    },
    props: {
      decorations(state) {
        const suffix = ghostKey.getState(state);
        const at = suffix ? ghostAt(state) : undefined;
        if (!suffix || at === undefined) return null;
        return DecorationSet.create(state.doc, [
          Decoration.widget(
            at,
            () => {
              const span = document.createElement("span");
              span.className = "acpmux-ghost-text";
              span.textContent = suffix;
              span.setAttribute("aria-hidden", "true");
              span.contentEditable = "false";
              return span;
            },
            { side: 1, key: `ghost:${suffix}`, ignoreSelection: true },
          ),
        ]);
      },
    },
  });
}

/// A field's ghost plugin and the source the page writes, made once per page.
export function useGhostText(): { source: GhostSource; plugins: Plugin[] } {
  const [made] = useState(() => {
    const source = ghostSource();
    return { source, plugins: [ghostTextPlugin(source)] };
  });
  return made;
}

/// Shows `suffix` (empty: none) in the field after each render that changes it: the editor's own
/// transaction, never a React state of the field.
export function useGhostSuffix(source: GhostSource, suffix: string): void {
  useLayoutEffect(() => source.set(suffix), [source, suffix]);
}
