// The sign-in card's words (Localizable.xcstrings beside it, generated/strings.json by
// scripts/pages/gen-strings.mjs `signIn`). Settings and Onboarding also read the same catalog
// through their own tables, so their rows and the card speak one language.
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { createStrings, type Strings } from "../i18n";
import table from "./generated/strings.json";

export function signInStrings(languages?: readonly string[]): Strings {
  return createStrings(table, languages);
}

/** The card's strings, again after each app language change. */
export function useSignInStrings(): Strings {
  const [strings, setStrings] = useState(() => signInStrings());
  useEffect(() => {
    const view = globalThis.window;
    if (!view) return;
    const doc = view.document;
    const follow = () =>
      setStrings((prev) => {
        const next = signInStrings();
        return next.language === prev.language ? prev : next;
      });
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      view.addEventListener("languagechange", follow);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      view.removeEventListener("languagechange", follow);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else {
        attach();
        follow();
      }
    }, doc);
    if (!isPageHidden(doc)) attach();
    return () => {
      stopVisibility();
      detach();
    };
  }, []);
  return strings;
}
