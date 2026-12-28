import { useMemo, useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useStore } from "../context";
import { Icon } from "../icons";
import { rowsByKey, type Choice } from "../schema";
import { t, text } from "../strings";
import { Select } from "./Select";
import type { EditorProps } from "./types";

/** The row whose choices a map's values take: `browser.siteEngines` maps a site to an engine. */
const VALUE_CHOICES: Readonly<Record<string, string>> = { "browser.siteEngines": "browser.defaultEngine" };

/** What a map's empty line suggests for its key and value: a site for site engines, a name and its prompt for saved
 * prompts; none for any other map, so no list of names suggests a host (first-run findings N7). */
function mapPlaceholders(key: string): { key?: string; value?: string } {
  if (key === "browser.siteEngines") return { key: t("settingsPage.hostPlaceholder") };
  if (key === "agentPane.savedPrompts")
    return {
      key: t("settingsWindow.agentSkills.newCommand.name"),
      value: t("settingsWindow.agentSkills.newCommand.prompt"),
    };
  return {};
}

const WHITESPACE_RE = /\s/;

/** A map key such as `spotify.com` or `amazon.com/gp/video`: not empty, no spaces. */
function isMapKey(key: string): boolean {
  return key !== "" && !WHITESPACE_RE.test(key);
}

/**
 * A `string_map` row (browser.siteEngines): one line per key, in key order, with its value (a menu
 * when the values are fixed choices, else a text field) and Remove; the last line adds a key. Each
 * change writes the whole map, as cmux.json holds it.
 */
export function StringMapEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const { map, keys } = useMemo(() => {
    const entries: Record<string, string> = {};
    const keyList: string[] = [];
    if (typeof value === "object" && value !== null && !Array.isArray(value)) {
      const record = value as Record<string, unknown>;
      for (const key in record) {
        if (!Object.prototype.hasOwnProperty.call(record, key) || key === "__proto__") continue;
        entries[key] = String(record[key]);
        keyList.push(key);
      }
      if (keyList.length > 1) keyList.sort();
    }
    return { map: entries, keys: keyList };
  }, [value]);
  const choices: Choice[] | undefined = rowsByKey.get(VALUE_CHOICES[row.key] ?? "")?.choices;
  const [draftKey, setDraftKey] = useState("");
  const [draftValue, setDraftValue] = useState(choices?.[0]?.value ?? "");
  const [invalid, setInvalid] = useState(false);
  const [emptyValue, setEmptyValue] = useState(false);
  const write = (next: Record<string, string>) => void store.set(row.key, next);
  const add = () => {
    const key = draftKey.trim();
    if (key === "") return;
    if (!isMapKey(key)) return setInvalid(true);
    // An empty value marks its own field (Saved Prompts' prompt), not the name, which is fine.
    if (draftValue === "") return setEmptyValue(true);
    setInvalid(false);
    setEmptyValue(false);
    setDraftKey("");
    write({ ...map, [key]: draftValue });
  };
  const placeholder = mapPlaceholders(row.key);
  const valueControl = (current: string, onChange: (next: string) => void, hint?: string, missing = false) =>
    choices ? (
      <Select value={current} disabled={disabled} labelId={labelId} onChange={onChange}>
        {choices.map((choice) => (
          <option key={choice.value} value={choice.value}>
            {text(choice.title)}
          </option>
        ))}
      </Select>
    ) : (
      <Input
        className="field text"
        type="text"
        spellCheck={false}
        value={current}
        placeholder={hint}
        disabled={disabled}
        aria-labelledby={labelId}
        aria-invalid={missing || undefined}
        onChange={(event) => onChange(event.currentTarget.value)}
      />
    );
  return (
    <span className="string-map" data-string-map="">
      {keys.map((key) => (
        <span key={key} className="string-map-item" data-map-key={key}>
          <span className="string-map-key selectable">{key}</span>
          {valueControl(map[key]!, (next) => write({ ...map, [key]: next }))}
          <Button
            type="button"
            icon
            size="sm"
            variant="ghost"
            className="icon-button"
            aria-label={`${t("settingsPage.remove")} ${key}`}
            disabled={disabled}
            onClick={() => {
              const next = { ...map };
              delete next[key];
              write(next);
            }}
          >
            <Icon name="xmark" />
          </Button>
        </span>
      ))}
      {/* A form, so Return in the site field adds as the Add button does. */}
      <form
        className="string-map-item"
        onSubmit={(event) => {
          event.preventDefault();
          add();
        }}
      >
        <Input
          className="field token-input"
          type="text"
          spellCheck={false}
          data-map-new-key=""
          value={draftKey}
          placeholder={placeholder.key}
          disabled={disabled}
          aria-labelledby={labelId}
          aria-invalid={invalid}
          onChange={(event) => {
            setDraftKey(event.currentTarget.value);
            if (invalid) setInvalid(false);
          }}
        />
        <span data-map-new-value="">
          {valueControl(
            draftValue,
            (next) => {
              setDraftValue(next);
              if (emptyValue) setEmptyValue(false);
            },
            placeholder.value,
            emptyValue,
          )}
        </span>
        <Button type="submit" className="button" data-map-add="" disabled={disabled}>
          {t("settingsPage.add")}
        </Button>
      </form>
      {invalid && (
        <span className="field-error" role="alert">
          {t(row.key === "browser.siteEngines" ? "settingsPage.invalidSite" : "settingsPage.invalidMapKey")}
        </span>
      )}
    </span>
  );
}
