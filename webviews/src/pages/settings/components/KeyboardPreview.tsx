import { useRowState } from "../context";
import "../keyboardPreview.css";

const NAV_KEYS: Readonly<Record<string, { label: string; caps: readonly string[] }>> = {
  standard: { label: "Standard", caps: ["↑", "↓", "←", "→"] },
  vim: { label: "Vim", caps: ["j", "k", "h", "l", "gg", "G"] },
  emacs: { label: "Emacs", caps: ["⌃N", "⌃P", "⌃F", "⌃B"] },
};

/**
 * Compact live keymap & ⌘1–⌘9 target strip preview at the top of Settings > Keyboard.
 * Reflects `app.keyStyle`, `sidebar.stepping`, `sidebar.steppingWraps`, `tabs.commandDigits`,
 * `sidebar.cmd9`, and `shortcuts.showModifierHoldHints` in real time.
 */
export function KeyboardPreview() {
  const keyStyleRaw = useRowState("app.keyStyle").value;
  const keyStyle = typeof keyStyleRaw === "string" && keyStyleRaw in NAV_KEYS ? keyStyleRaw : "standard";
  const nav = NAV_KEYS[keyStyle]!;
  const digitsTarget = useRowState("tabs.commandDigits").value === "tabs" ? "tabs" : "workspaces";
  const cmd9 = useRowState("sidebar.cmd9").value === "ninth" ? "ninth" : "last";
  const stepping = useRowState("sidebar.stepping").value === "workspacesOnly" ? "workspacesOnly" : "allItems";
  const wraps = useRowState("sidebar.steppingWraps").value !== false;
  const holdHints = useRowState("shortcuts.showModifierHoldHints").value !== false;

  const slots =
    digitsTarget === "tabs"
      ? [
          { key: "⌘1", name: "zsh", active: true },
          { key: "⌘2", name: "editor.tsx", active: false },
          { key: "⌘9", name: cmd9 === "ninth" ? "Tab #9" : "Last tab", active: false },
        ]
      : [
          { key: "⌘1", name: "cmux-next", active: true },
          { key: "⌘2", name: "api-server", active: false },
          { key: "⌘9", name: cmd9 === "ninth" ? "Item #9" : "Last item", active: false },
        ];

  return (
    <div className="kb-preview-wrap" data-keyboard-preview="" aria-hidden="true">
      <div className="kb-preview-card">
        <div className="kb-pane" data-kb-nav-pane="">
          <div className="kb-pane-head">
            <span>Navigation keys</span>
            <span data-kb-style-label="">{nav.label}</span>
          </div>
          <div className="kb-keys" data-kb-caps="">
            {nav.caps.map((cap) => (
              <kbd key={cap} className="kb-cap">
                {cap}
              </kbd>
            ))}
          </div>
          <div className="kb-meta" data-kb-step-meta="">
            ⌃⌘[ / ⌃⌘] {stepping === "workspacesOnly" ? "workspaces only" : "every item"} ·{" "}
            {wraps ? "wraps at ends" : "stops at ends"}
          </div>
        </div>

        <div className="kb-pane" data-kb-digits-pane="">
          <div className="kb-pane-head">
            <span>⌘1 – ⌘9 target</span>
            <span data-kb-target-label="">{digitsTarget === "tabs" ? "Tabs" : "Workspaces"}</span>
          </div>
          <div className="kb-strip" data-kb-strip="">
            {slots.slice(0, 2).map((slot) => (
              <span key={slot.key} className="kb-slot" data-active={slot.active ? "" : undefined}>
                <span className="kb-slot-hint">{slot.key}</span>
                <span>{slot.name}</span>
              </span>
            ))}
            <span className="kb-slot-ellipsis">…</span>
            <span className="kb-slot" data-kb-cmd9-slot="">
              <span className="kb-slot-hint">{slots[2]!.key}</span>
              <span>{slots[2]!.name}</span>
            </span>
          </div>
          <div className="kb-meta" data-kb-hints-meta="">
            ⌘9 → {cmd9 === "ninth" ? "ninth item" : "last item"} · {holdHints ? "Hold ⌘ hints on" : "Hold ⌘ hints off"}
          </div>
        </div>
      </div>
    </div>
  );
}
