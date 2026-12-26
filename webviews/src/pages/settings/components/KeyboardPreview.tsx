import { useRowState } from "../context";
import { Icon } from "../icons";
import "../keyboardPreview.css";

const NAV_KEYS: Readonly<Record<string, { label: string; caps: readonly string[] }>> = {
  standard: { label: "Standard", caps: ["↑", "↓", "←", "→"] },
  vim: { label: "Vim", caps: ["j", "k", "h", "l", "gg", "G"] },
  emacs: { label: "Emacs", caps: ["⌃N", "⌃P", "⌃F", "⌃B"] },
};

/**
 * Compact live tactile keycap & separated ⌘1–⌘9 target preview at the top of Settings > Keyboard.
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
          { key: "⌘1", name: "zsh", icon: "terminal", active: true },
          { key: "⌘2", name: "editor.tsx", icon: "chevron.left.forwardslash.chevron.right", active: false },
          { key: "⌘9", name: cmd9 === "ninth" ? "Tab #9" : "Last tab", icon: "rectangle.tabs", active: false },
        ]
      : [
          { key: "⌘1", name: "cmux-next", icon: "folder", active: true },
          { key: "⌘2", name: "api-server", icon: "folder", active: false },
          { key: "⌘9", name: cmd9 === "ninth" ? "Item #9" : "Last item", icon: "folder", active: false },
        ];

  return (
    <div className="kb-preview-wrap" data-keyboard-preview="" aria-hidden="true">
      <div className="kb-preview-card">
        <div className="kb-pane" data-kb-nav-pane="">
          <div className="kb-pane-head">
            <span>Navigation keys</span>
            <span className="kb-badge" data-kb-style-label="">
              {nav.label}
            </span>
          </div>

          <div className="kb-keys" data-kb-caps="">
            {nav.caps.map((cap) => (
              <kbd key={cap} className="kb-cap">
                {cap}
              </kbd>
            ))}
          </div>

          <div className="kb-foot" data-kb-step-meta="">
            <span className="kb-step-caps">
              <kbd className="kb-cap kb-cap-sm">⌃⌘[</kbd>
              <kbd className="kb-cap kb-cap-sm">⌃⌘]</kbd>
            </span>
            <span>
              {stepping === "workspacesOnly" ? "Workspaces only" : "Every item"} · {wraps ? "Wraps" : "Stops at ends"}
            </span>
          </div>
        </div>

        <div className="kb-pane" data-kb-digits-pane="">
          <div className="kb-pane-head">
            <span>⌘1 – ⌘9 shortcuts</span>
            <span className="kb-badge" data-kb-target-label="">
              {digitsTarget === "tabs" ? "Tabs" : "Workspaces"}
            </span>
          </div>

          <div className="kb-targets" data-kb-strip="">
            {slots.slice(0, 2).map((slot) => (
              <span key={slot.key} className="kb-target" data-active={slot.active ? "" : undefined}>
                <kbd className="kb-cap kb-cap-sm">{slot.key}</kbd>
                <span className="kb-target-label">
                  <Icon name={slot.icon} />
                  <span>{slot.name}</span>
                </span>
              </span>
            ))}
            <span className="kb-target-ellipsis">…</span>
            <span className="kb-target" data-kb-cmd9-slot="">
              <kbd className="kb-cap kb-cap-sm">{slots[2]!.key}</kbd>
              <span className="kb-target-label">
                <span>{slots[2]!.name}</span>
              </span>
            </span>
          </div>

          <div className="kb-foot" data-kb-hints-meta="">
            <span className="kb-chip">⌘9 → {cmd9 === "ninth" ? "ninth item" : "last item"}</span>
            <span className="kb-chip">{holdHints ? "Hold ⌘ hints on" : "Hold ⌘ hints off"}</span>
          </div>
        </div>
      </div>
    </div>
  );
}
