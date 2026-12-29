// A page root that follows the app's language live (Settings > General > Language). The page's
// components take a `strings` prop; on each `languagechange` (shared/appLanguage.ts) the root draws
// again with a new `Strings` for the new language, which re-renders every component that reads it
// (the React Compiler's memoized blocks depend on the prop), keeping their state. Hibernates the
// languagechange listener while hidden and catches up on reveal so parked tabs skip full re-renders.
import type { ReactNode } from "react";
import type { Root } from "react-dom/client";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { createStrings, type Strings, type StringTable } from "./i18n";

/** Renders `draw(strings)` into `root` now and again after each language change; `title` names
 *  the document's title. Returns the strings it drew first. */
export function renderLocalized(
  root: Root,
  table: StringTable,
  draw: (strings: Strings) => ReactNode,
  title?: (strings: Strings) => string,
): Strings {
  let strings = createStrings(table);
  const paint = () => {
    if (title) document.title = title(strings);
    root.render(draw(strings));
  };
  paint();
  const doc = globalThis.document;
  const view = doc?.defaultView;
  if (!view) return strings;

  const sync = () => {
    const next = createStrings(table);
    if (next.language === strings.language) return;
    strings = next;
    paint();
  };

  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    view.addEventListener("languagechange", sync);
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    view.removeEventListener("languagechange", sync);
  };

  if (!isPageHidden(doc)) attach();
  onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
    } else {
      attach();
      sync();
    }
  }, doc);

  return strings;
}
