import { useId } from "react";
import { ContextMenu } from "../../../ui/ContextMenu";
import { useRowState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { familyStack } from "../fontPreviewModel";
import "../terminalCursor.css";
import { useRowMenu } from "./SettingRow";
import {
  CURSOR_SHAPE_OPTIONS,
  TERMINAL_CURSOR_BLINK_KEY,
  TERMINAL_CURSOR_STYLE_KEY,
  TERMINAL_FONT_FAMILY_KEY,
  cursorStatusSummary,
  isCursorShape,
} from "./terminalCursorKeys";

/**
 * Replaces the dry `Cursor style` and `Cursor blink` dropdowns on Terminal settings with a live
 * miniature terminal prompt preview, four visual cursor-shape selector tiles (`Block`, `Bar`,
 * `Underline`, `Hollow`), and a native `Blink cursor` switch. Both underlying settings keep their
 * own `data-row-key` and right-click `Copy Key` / `Reset to Default` menus, while search results
 * continue rendering individual rows.
 */
export function TerminalCursorPicker() {
  const store = useStore();
  const styleState = useRowState(TERMINAL_CURSOR_STYLE_KEY);
  const blinkState = useRowState(TERMINAL_CURSOR_BLINK_KEY);
  const fontState = useRowState(TERMINAL_FONT_FAMILY_KEY);
  const styleMenu = useRowMenu(TERMINAL_CURSOR_STYLE_KEY);
  const blinkMenu = useRowMenu(TERMINAL_CURSOR_BLINK_KEY);
  const radioName = useId();
  const blinkLabelId = useId();

  const styleDisabled = !styleState.connected || !styleState.readable || styleState.managed !== null;
  const blinkDisabled = !blinkState.connected || !blinkState.readable || blinkState.managed !== null;

  const selectedShape = isCursorShape(styleState.value) ? styleState.value : null;
  const previewShape = selectedShape ?? "block";
  const blinkOn = blinkState.value === "on";
  const fontName = typeof fontState.value === "string" && fontState.value.trim() ? fontState.value : null;

  return (
    <div className="row tc-picker-row" data-terminal-cursor-picker="">
      <div className="tc-picker-head">
        <div className="row-title">Cursor</div>
        <div className="row-help">Choose cursor shape and blinking in terminal panes.</div>
      </div>

      <div className="tc-preview" data-terminal-cursor-preview="" aria-hidden="true">
        <div className="tc-prompt" style={{ fontFamily: familyStack(fontName, "code") }}>
          <span className="tc-path">~/Projects/cmux</span>
          <span className="tc-branch">main</span>
          <span className="tc-chevron">❯</span>
          <span className="tc-cmd">
            git status
            <span
              className="tc-live-cursor"
              data-tc-live-cursor=""
              data-shape={previewShape}
              data-blink={blinkOn ? "" : undefined}
            />
          </span>
        </div>
        <span className="tc-status" data-tc-status="">
          {cursorStatusSummary(styleState.value, blinkState.value)}
        </span>
      </div>

      <div className="tc-controls">
        <ContextMenu className="tc-style-menu" items={styleMenu}>
          <div className="tc-style-wrap" data-row-key={TERMINAL_CURSOR_STYLE_KEY} data-kind="choice" tabIndex={-1}>
            <span className="row-title crafted-sr-radio">Cursor style</span>
            <div className="row-control">
              <div className="tc-tiles" data-terminal-cursor-tiles="" role="radiogroup" aria-label="Cursor style">
                {CURSOR_SHAPE_OPTIONS.map((option) => {
                  const on = selectedShape === option.value;
                  return (
                    <label key={option.value} className="tc-tile" data-on={on ? "" : undefined}>
                      <input
                        type="radio"
                        className="crafted-sr-radio"
                        name={radioName}
                        value={option.value}
                        aria-label={option.label}
                        checked={on}
                        disabled={styleDisabled}
                        onChange={() => void store.set(TERMINAL_CURSOR_STYLE_KEY, option.value)}
                      />
                      <span className="tc-tile-box" aria-hidden="true">
                        <span className="tc-mini-prompt">❯</span>
                        <span className={`tc-mini-glyph tc-mini-glyph-${option.value}`} />
                      </span>
                      <span>{option.label}</span>
                    </label>
                  );
                })}
              </div>
            </div>
          </div>
        </ContextMenu>

        <ContextMenu className="tc-blink-menu" items={blinkMenu}>
          <div
            className="tc-blink-card"
            data-row-key={TERMINAL_CURSOR_BLINK_KEY}
            data-kind="choice"
            data-checked={blinkOn ? "" : undefined}
            tabIndex={-1}
          >
            <span className="row-title tc-blink-label" id={blinkLabelId}>
              Blink cursor
            </span>
            <div className="row-control">
              <Switch
                checked={blinkOn}
                disabled={blinkDisabled}
                labelId={blinkLabelId}
                onToggle={(next) => void store.set(TERMINAL_CURSOR_BLINK_KEY, next ? "on" : "off")}
              />
            </div>
          </div>
        </ContextMenu>
      </div>
    </div>
  );
}
