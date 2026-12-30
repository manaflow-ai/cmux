// The Theme section's notice: colors the person's Ghostty config sets itself (`background = …`).
// Ghostty applies the config over the theme, so no theme can change them while the lines stay.
// It names the keys and their lines, and Let Themes Set Colors turns those lines into comments
// (the host keeps the old values in the file). Data: the host lists' `theme_overrides`, live
// through cmux.settings.host.changed.
import { useMemo, useState } from "react";
import { Button } from "../../../ui/Button";
import { deepEqual, useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import { SETTINGS_SENTENCES, type ThemeOverride } from "../ops";
import { userMessage } from "../../shared/userMessage";
import { locale, t } from "../strings";
import { intl } from "../../../ui/intl";

const EMPTY_OVERRIDES: ThemeOverride[] = [];
const EMPTY_SOURCES: string[] = [];

async function runReleaseThemeOverrides(
  store: ReturnType<typeof useStore>,
  setBusy: (busy: boolean) => void,
  setError: (error: string | null) => void,
): Promise<void> {
  setBusy(true);
  try {
    const reply = await store.releaseThemeOverrides();
    setError(reply.ok ? null : userMessage(reply.error, SETTINGS_SENTENCES));
  } finally {
    setBusy(false);
  }
}

/** "background and foreground" in the page's language. */
function keyList(overrides: readonly ThemeOverride[]): string {
  const seen = new Set<string>();
  const keys: string[] = [];
  for (let i = 0; i < overrides.length; i += 1) {
    const key = overrides[i]!.key;
    if (!seen.has(key)) {
      seen.add(key);
      keys.push(key);
    }
  }
  return intl.ListFormat(locale(), { type: "conjunction" }).format(keys);
}

/** One "~/.config/ghostty/config, lines 2, 3" per file, in load order. */
function sources(overrides: readonly ThemeOverride[]): string[] {
  const lines = new Map<string, number[]>();
  for (let i = 0; i < overrides.length; i += 1) {
    const override = overrides[i]!;
    let bucket = lines.get(override.file);
    if (!bucket) lines.set(override.file, (bucket = []));
    bucket.push(override.line);
  }
  const out: string[] = [];
  for (const [file, numbers] of lines) {
    if (numbers.length > 1) numbers.sort((a, b) => a - b);
    out.push(
      t(
        numbers.length === 1 ? "settingsPage.theme.overrides.line" : "settingsPage.theme.overrides.lines",
        file,
        numbers.join(", "),
      ),
    );
  }
  return out;
}

export function ThemeOverrides({ disabled }: { disabled: boolean }) {
  const store = useStore();
  const overrides = useSettingsSelector((s) => s.host?.theme_overrides ?? null, deepEqual) ?? EMPTY_OVERRIDES;
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const keysText = useMemo(() => (overrides.length > 0 ? keyList(overrides) : ""), [overrides]);
  const sourceLines = useMemo(() => (overrides.length > 0 ? sources(overrides) : EMPTY_SOURCES), [overrides]);
  if (overrides.length === 0) return null;
  const release = () => runReleaseThemeOverrides(store, setBusy, setError);
  return (
    <output className="theme-overrides" data-theme-overrides="">
      <Icon name="warning" />
      <div className="theme-overrides-body">
        <div className="theme-overrides-text">
          <span>{t("settingsPage.theme.overrides.message", keysText)}</span>
          {sourceLines.map((source) => (
            <span key={source} className="theme-overrides-source selectable">
              {source}
            </span>
          ))}
          {error && <span className="theme-overrides-error">{error}</span>}
        </div>
        <div className="theme-overrides-actions">
          <Button
            type="button"
            className="button"
            disabled={disabled || busy}
            title={t("settingsPage.theme.overrides.releaseHelp")}
            data-theme-overrides-action="release"
            onClick={() => void release()}
          >
            {t("settingsPage.theme.overrides.release")}
          </Button>
          <Button
            variant="ghost"
            type="button"
            className="link-button"
            data-theme-overrides-action="open"
            onClick={() => store.openThemeOverrides()}
          >
            {t("settingsPage.theme.overrides.open")}
          </Button>
        </div>
      </div>
    </output>
  );
}
