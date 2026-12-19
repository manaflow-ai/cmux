import { useStore } from "../context";
import { text } from "../strings";
import { BrowserToolbarIcon } from "./BrowserToolbarIcon";
import { BROWSER_TOOLBAR_ICONS } from "./browserToolbarIconPaths";
import { Switch } from "./ToggleEditor";
import type { EditorProps } from "./types";

const TOOLBAR_BUTTONS_KEY = "browser.toolbarButtons";

/**
 * Any subset of fixed choices (`browser.toolbarButtons`): compact 2-column native switch grid in
 * schema order. For `browser.toolbarButtons`, also renders a live mini browser toolbar strip above
 * the grid showing the real toolbar icons pinned beside the address bar.
 */
export function ChoiceSetEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const choices = row.choices ?? [];
  const selected = choiceSetValues(
    choices.map((choice) => choice.value),
    value === undefined || value === null ? row.default : value,
  );
  const toggle = (choice: string, on: boolean) => {
    const next = choices.map((item) => item.value).filter((item) => (item === choice ? on : selected.includes(item)));
    void store.set(row.key, next);
  };
  const showToolbarPreview = row.key === TOOLBAR_BUTTONS_KEY;

  return (
    <div className="choice-set-wrap" data-choice-set-wrap={showToolbarPreview ? "toolbar" : undefined}>
      {showToolbarPreview && (
        <div className="toolbar-preview" data-toolbar-preview="" aria-hidden="true">
          <span className="toolbar-preview-nav">
            <span className="toolbar-preview-btn">
              <BrowserToolbarIcon name="back" />
            </span>
            <span className="toolbar-preview-btn" data-dim="">
              <BrowserToolbarIcon name="forward" />
            </span>
            <span className="toolbar-preview-btn">
              <BrowserToolbarIcon name="reload" />
            </span>
          </span>
          <span className="toolbar-preview-url">
            <span className="toolbar-preview-url-text">cmux.com</span>
          </span>
          <span className="toolbar-preview-actions">
            {selected.map((choice) => (
              <span
                key={choice}
                className="toolbar-preview-btn toolbar-preview-pinned"
                data-toolbar-preview-btn={choice}
              >
                <BrowserToolbarIcon name={choice} />
              </span>
            ))}
            {selected.length > 0 && <span className="toolbar-preview-sep" />}
            <span className="toolbar-preview-btn toolbar-preview-more">
              <BrowserToolbarIcon name="more" />
            </span>
          </span>
        </div>
      )}
      <div className="choice-set-grid" data-choice-set="" aria-labelledby={labelId}>
        {choices.map((choice) => {
          const id = `${labelId}-${choice.value}`;
          const checked = selected.includes(choice.value);
          const hasIcon = showToolbarPreview && choice.value in BROWSER_TOOLBAR_ICONS;
          return (
            <div
              key={choice.value}
              className="choice-set-item"
              data-choice={choice.value}
              data-checked={checked ? "" : undefined}
            >
              <span className="choice-set-label">
                {hasIcon && (
                  <span className="choice-set-icon">
                    <BrowserToolbarIcon name={choice.value} />
                  </span>
                )}
                <span className="choice-set-name" id={id}>
                  {text(choice.title)}
                </span>
              </span>
              <Switch
                checked={checked}
                disabled={disabled}
                labelId={id}
                onToggle={(next) => toggle(choice.value, next)}
              />
            </div>
          );
        })}
      </div>
    </div>
  );
}

/** The stored values that are choices, in the choices order. */
export function choiceSetValues(choices: string[], value: unknown): string[] {
  const stored = Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : [];
  return choices.filter((choice) => stored.includes(choice));
}
