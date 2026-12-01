import React from "react";
import { KeyHint } from "../../ui/KeyHint";
import { useT } from "../../chat/transcript/i18n";

/// Start Agent's keys, always in view: Return starts the chat in the background, ⌘Return starts it
/// and opens it in a window, Escape hides the panel. The keys are the composer's own (Composer, useEscapeToDismiss), not
/// app shortcuts the user rebinds, so they are drawn as they are. The floating chat (cx-b9qi) keeps its
/// chat: Return sends, ⌘J folds it, ⌘⇧I includes the focused tab, ⌘Return moves it to a tab.
export function QuickKeyHints({ floating = false }: { floating?: boolean }) {
  const t = useT();
  const hints: [key: string, label: string][] = floating
    ? [
        ["↩", t("floating.key.send")],
        ["⌘J", t("floating.key.compact")],
        ["⌘⇧I", t("floating.key.include")],
        ["⌘↩", t("floating.key.moveToTab")],
        ["esc", t("quick.close")],
      ]
    : [
        ["↩", t("quick.start")],
        ["⌘↩", t("quick.startAndOpen")],
        ["esc", t("quick.close")],
      ];
  return (
    <footer className="acpmux-quick-keys" aria-label={t("quick.keys")}>
      {hints.map(([key, label], index) => (
        <React.Fragment key={key}>
          {index > 0 && (
            <span className="acpmux-quick-keys-dot" aria-hidden="true">
              ·
            </span>
          )}
          <span className="acpmux-quick-key">
            <KeyHint keys={key} aria-hidden="true" />
            {label}
          </span>
        </React.Fragment>
      ))}
    </footer>
  );
}
