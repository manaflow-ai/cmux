// The rest of an inline completion drawn after the caret, dimmed ("gm" shows "gm" then "ail.com"),
// as an address bar shows it. The text is no part of the document: a widget at the end of the last
// line, drawn only while the caret is there with nothing selected. Tab, → or End take it (the page's
// keys); Backspace drops it (newtab/NewTabScreen.tsx).
//
// The page computes a ghost for one text; the field draws it only while its own text is that text. So a
// key draws no stale ghost before the page ranks again, and a change that leaves the text as it was (an
// inline token's redraw) keeps the ghost the page still acts on: what Tab and Backspace act on is what shows.
import { Plugin, PluginKey, type EditorState } from "@milkdown/kit/prose/state";
import { Decoration, DecorationSet } from "@milkdown/kit/prose/view";
import { useLayoutEffect, useState } from "react";

/// A ghost: the `suffix` drawn after `text`, the field's text it was computed for.
export type Ghost = { suffix: string; text: string };

const NO_GHOST: Ghost = { suffix: "", text: "" };

export const ghostKey = new PluginKey<Ghost>("acpmux-ghost-text");

/// The ghost the page wants drawn: set from React, read by the plugin.
export type GhostSource = {
  get(): Ghost;
  set(suffix: string, text: string): void;
  subscribe(listener: () => void): () => void;
};

export function ghostSource(): GhostSource {
  let ghost = NO_GHOST;
  const listeners = new Set<() => void>();
  return {
    get: () => ghost,
    set(suffix, text) {
      const next = suffix ? { suffix, text } : NO_GHOST;
      if (next.suffix === ghost.suffix && next.text === ghost.text) return;
      ghost = next;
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

/// The ghost's widget in `state`, or null: only while the field's text is the ghost's text and the caret ends it.
export function ghostDecorations(state: EditorState, ghost: Ghost): DecorationSet | null {
  if (!ghost.suffix || state.doc.textContent !== ghost.text) return null;
  const at = ghostAt(state);
  if (at === undefined) return null;
  const { suffix } = ghost;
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
}

/// Draws `source`'s ghost after the caret. One plugin per field.
export function ghostTextPlugin(source: GhostSource): Plugin {
  return new Plugin({
    key: ghostKey,
    state: {
      init: () => source.get(),
      apply: (tr, value) => (tr.getMeta(ghostKey) as Ghost | undefined) ?? value,
    },
    view: (view) => {
      const stop = source.subscribe(() => {
        if (!view.isDestroyed)
          view.dispatch(view.state.tr.setMeta(ghostKey, source.get()).setMeta("addToHistory", false));
      });
      return { destroy: stop };
    },
    props: {
      decorations(state) {
        return ghostDecorations(state, ghostKey.getState(state) ?? NO_GHOST);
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

/// Shows `suffix` (empty: none) after `text` in the field, after each render that changes either: the editor's
/// own transaction, never a React state of the field.
export function useGhostSuffix(source: GhostSource, suffix: string, text: string): void {
  useLayoutEffect(() => source.set(suffix, text), [source, suffix, text]);
}
