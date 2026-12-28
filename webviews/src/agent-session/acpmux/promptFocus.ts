import {
  createContext,
  createElement,
  useCallback,
  useContext,
  useLayoutEffect,
  useState,
  type ReactNode,
} from "react";

// After a model pick the keyboard is in the prompt (Lawrence 2026-10-22: "after selecting a model my
// keyboard should be focused in text area"). A composer hands its chips the way to focus its prompt
// (the chat's Markdown field or shell line, the New Tab's field); the model picker calls it once a
// pick closes it, where a menu would otherwise hand focus back to the model button.
export const PromptFocus = createContext<(() => void) | null>(null);

/// Hands the chips under it `focus`, as one function for the provider's whole life: the composer
/// builds `focus` again on each of its renders, every keystroke among them, and a new context value
/// drew each chip that reads it (the model picker and its menus) again on every key (CMUX-571).
/// The function calls the latest `focus` passed.
function createFocusHolder(initial: () => void) {
  let current = initial;
  return {
    update(next: () => void) {
      current = next;
    },
    stable: () => current(),
  };
}

export function PromptFocusProvider({ focus, children }: { focus: () => void; children?: ReactNode }) {
  const [holder] = useState(() => createFocusHolder(focus));
  useLayoutEffect(() => {
    holder.update(focus);
  }, [holder, focus]);
  return createElement(PromptFocus, { value: holder.stable }, children);
}

/// Focuses the prompt of the composer around the caller, as its latest render handed it; returns
/// false when there is none (the picker on its own in the gallery), so the caller keeps its own focus.
/// The provider's function is one for its whole life (PromptFocusProvider), so this one is too.
export function usePromptFocus(): () => boolean {
  const focus = useContext(PromptFocus);
  return useCallback(() => {
    if (!focus) return false;
    focus();
    return true;
  }, [focus]);
}
