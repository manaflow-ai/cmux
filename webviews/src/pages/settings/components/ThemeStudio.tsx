// The Theme section (P3, P4): a full preview, then one card of rows. The terminal theme
// (`appearance.theme`) and the app theme (`appearance.appTheme`: match the terminal theme, or its own
// pick) share one Match System Appearance switch for a light and dark pair, and the accent
// (`appearance.accent`) is a swatch popup. Every theme choice is the same ThemePicker. The card also
// shows the contrast the derived app tokens reach and the active window's scope overrides inline
// (no space/workspace/terminal tabs), and ends with the Highlight Color (`appearance.highlightColor`,
// the app's one selected-text color). Overrides and the app theme are the host's theme levels. The
// schema's App Theme group lists the same keys; SectionView draws none of them a second time.
import { useCallback, useEffect, useId, useMemo, useRef, useState, type ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { ContextMenu, type ContextMenuItem } from "../../../ui/ContextMenu";
import { APP_ACCENTS, contrastReport, deriveAppTheme, type AppAccent } from "../../../theme/appTheme";
import type { GhosttyTheme } from "../../../theme/ghosttyTheme";
import {
  isEdited,
  themeEditKey,
  withAllEdits,
  type ThemeEditMap,
  type ThemeEditToken,
} from "../../../theme/themeEdits";
import { accentChoices } from "../accentChoices";
import { useColorScheme } from "../colorScheme";
import { useRowState, useSettingsState, useStore, type RowState } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { Icon } from "../icons";
import { revealRow } from "../keyboard";
import { rowsByKey } from "../schema";
import { managedOf, valueOf } from "../store";
import { t, text } from "../strings";
import {
  configThemeColors,
  DEFAULT_DARK,
  DEFAULT_LIGHT,
  fallbackThemeName,
  terminalThemeColors,
} from "../themeDefaults";
import { namesForSide } from "../themeSides";
import { formatThemeSpec, parseThemeSpec, themeFor, type ThemeSpec } from "../themeSpec";
import { AccentPicker } from "./AccentPicker";
import { ScopeOverrides } from "./ScopeOverrides";
import { RowFrame, RowStatus, SettingRow, useRowMenu } from "./SettingRow";
import { ThemeFiles } from "./ThemeFiles";
import { ThemeOverrides } from "./ThemeOverrides";
import { ThemePreview } from "./ThemePreview";
import { ThemePicker, useThemeFavorites } from "./ThemePicker";
import { ThemeTokens } from "./ThemeTokens";
import {
  THEME_KEY,
  APP_THEME_KEY,
  THEME_EDITS_KEY,
  ACCENT_KEY,
  HIGHLIGHT_COLOR_KEY,
  ROTATE_FAVORITES_KEY,
  THEME_FILE_KEY,
  SELECTION_KEY,
  DOCTOR_NOTICE_KEY,
  APPEARANCE_MODE_KEY,
} from "../cardRows";

export {
  THEME_KEY,
  APP_THEME_KEY,
  THEME_EDITS_KEY,
  ACCENT_KEY,
  HIGHLIGHT_COLOR_KEY,
  ROTATE_FAVORITES_KEY,
  THEME_FILE_KEY,
};
const FOLLOW_TERMINAL = "followTerminal";

export function ThemeStudio({ focus = null }: { focus?: string | null } = {}) {
  const store = useStore();
  const state = useSettingsState();
  const scheme = useColorScheme();
  const ids = {
    theme: useId(),
    match: useId(),
    light: useId(),
    dark: useId(),
    app: useId(),
    "app-light": useId(),
    "app-dark": useId(),
    accent: useId(),
    wholeApp: useId(),
    themeFileOpen: useId(),
  };
  const [previewing, setPreviewing] = useState<{ name: string; target: "terminal" | "app" } | null>(null);
  const previewOwners = useRef(new Map<"terminal" | "app", object>());
  // Preview on the Whole App (Leo, 2026-11-04: "theme previews, like for not just the terminal, but the
  // app itself"): while the app has its own App Theme, terminal theme previews and picks also set
  // the App Theme to match the terminal. Off until the person turns it on; it is a way to pick, not
  // a setting.
  const [wholeApp, setWholeApp] = useState(false);
  const load = useCallback((node: HTMLElement | null) => void (node && store.loadThemeColors()), [store]);

  const row = rowsByKey.get(THEME_KEY)!;
  const spec = parseThemeSpec(valueOf(state, THEME_KEY));
  const managed = managedOf(state, THEME_KEY);
  const disabled = !state.connected || !state.readable || managed !== null;
  const names = state.domains.themes;
  // Each theme with the user's edits (appearance.themeEdits): what the app shows for it.
  const edits = valueOf(state, THEME_EDITS_KEY) as ThemeEditMap | null;
  const colors = useMemo(() => withAllEdits(state.themeColors, edits), [state.themeColors, edits]);
  const custom = (name: string) => isEdited(edits, name);
  // The starred themes every picker here lists first (appearance.favoriteThemes).
  const starred = useThemeFavorites();
  const editsManaged = managedOf(state, THEME_EDITS_KEY);
  // A token's live preview, at most every 80 ms: each one reloads the terminals' config.
  const pendingEdit = useRef<{ timer: ReturnType<typeof setTimeout> | null; next: ThemeEditMap | null }>({
    timer: null,
    next: null,
  });
  // Leaving the page with a token's tuner open ends its preview: the app goes back to what is saved.
  useEffect(
    () => () => {
      const pending = pendingEdit.current;
      if (pending.timer) clearTimeout(pending.timer);
      if (pending.timer || pending.next) store.previewEnd(THEME_EDITS_KEY);
    },
    [store],
  );
  const withEdit = (theme: string, token: ThemeEditToken, color: string | null): ThemeEditMap => {
    const next: Record<string, string> = { ...edits };
    if (color) next[themeEditKey(theme, token)] = color;
    else delete next[themeEditKey(theme, token)];
    return next;
  };
  const previewEdit = (theme: string, token: ThemeEditToken, color: string | null) => {
    const pending = pendingEdit.current;
    if (color === null) {
      if (pending.timer) clearTimeout(pending.timer);
      pending.timer = null;
      pending.next = null;
      store.previewEnd(THEME_EDITS_KEY);
      return;
    }
    pending.next = withEdit(theme, token, color);
    pending.timer ??= setTimeout(() => {
      pending.timer = null;
      if (pending.next) store.preview(THEME_EDITS_KEY, pending.next);
    }, 80);
  };
  const commitEdit = (theme: string, token: ThemeEditToken, color: string | null) => {
    const next = withEdit(theme, token, color);
    return Object.keys(next).length > 0 ? store.set(THEME_EDITS_KEY, next) : store.reset(THEME_EDITS_KEY);
  };
  const fallbackName = fallbackThemeName(scheme);
  // The Ghostty config's own colors, from the host while appearance.theme is unset.
  const configLabel = t("settingsWindow.themeUseConfig");
  const configColors = configThemeColors(state.host?.theme?.config, colors, scheme, configLabel);
  // appearance.appTheme: followTerminal (the default) or a theme apart from the terminal's.
  const appRow = rowsByKey.get(APP_THEME_KEY);
  const appValue = valueOf(state, APP_THEME_KEY);
  const appSpec = typeof appValue === "string" && appValue !== FOLLOW_TERMINAL ? parseThemeSpec(appValue) : null;
  const appManaged = managedOf(state, APP_THEME_KEY);
  const wholeAppOn = wholeApp && appSpec !== null && appManaged === null;
  // Right-click on a row's title: the same menu as every other setting row (cx-64hi).
  const themeMenu = useRowMenu(THEME_KEY);
  const appMenu = useRowMenu(APP_THEME_KEY);
  const accentMenu = useRowMenu(ACCENT_KEY);
  const themeFileMenu = useRowMenu(THEME_FILE_KEY);
  const appState = useRowState(APP_THEME_KEY);
  const appDisabled = !state.connected || !state.readable || appManaged !== null;
  const appPaired = appSpec?.kind === "pair";
  const themeState = useRowState(THEME_KEY);
  const accentRow = rowsByKey.get(ACCENT_KEY);
  const selectionRow = rowsByKey.get(SELECTION_KEY);
  const highlightRow = rowsByKey.get(HIGHLIGHT_COLOR_KEY);
  const rotateRow = rowsByKey.get(ROTATE_FAVORITES_KEY);
  const themeFileRow = rowsByKey.get(THEME_FILE_KEY);
  const doctorNoticeRow = rowsByKey.get(DOCTOR_NOTICE_KEY);
  const modeRow = rowsByKey.get(APPEARANCE_MODE_KEY);
  const accentState = useRowState(ACCENT_KEY);
  // The row `?focus=` names, once the owner's values arrive (before that every control is disabled),
  // revealed once: a row that mounts later (Match System Appearance swapping the rows) never takes
  // the focus back from the control just used.
  const revealed = useRef<string | null>(null);
  const focused = state.readable && focus !== revealed.current ? focus : null;
  const markRevealed = () => void (revealed.current = focus);
  // A route without `?focus=` forgets the revealed row, so Back to the same `?focus=` reveals it again.
  useEffect(() => {
    if (focus === null) revealed.current = null;
  }, [focus]);

  const lookup = (name: string | null): GhosttyTheme | undefined => (name ? colors?.get(name) : undefined);
  const terminal =
    previewing?.target === "terminal"
      ? lookup(previewing.name)
      : terminalThemeColors(valueOf(state, THEME_KEY), colors, scheme, configColors);
  const appSource =
    (previewing?.target === "app" || (previewing?.target === "terminal" && wholeAppOn)
      ? lookup(previewing.name)
      : appSpec
        ? lookup(themeFor(appSpec, scheme, fallbackName))
        : undefined) ?? terminal;
  // The preview shows the accent the app uses; Art Color's hue comes from the art, so neutral here.
  const accentValue = typeof accentState.value === "string" ? accentState.value : "neutral";
  const accent: AppAccent = (APP_ACCENTS as readonly string[]).includes(accentValue)
    ? (accentValue as AppAccent)
    : "neutral";
  const app = appSource ? deriveAppTheme(appSource, accent) : null;
  const accents = useMemo(() => (accentRow ? accentChoices(accentRow, appSource) : []), [accentRow, appSource]);

  const write = (next: ThemeSpec | null) =>
    next ? store.set(THEME_KEY, formatThemeSpec(next)) : store.reset(THEME_KEY);
  const previewTerminal = (name: string | null, owner?: object) => {
    if (name) {
      previewOwners.current.set("terminal", owner ?? {});
      setPreviewing({ name, target: "terminal" });
      store.preview(THEME_KEY, name, owner, wholeAppOn ? [{ key: APP_THEME_KEY, value: "followTerminal" }] : undefined);
    } else if (!owner || previewOwners.current.get("terminal") === owner) {
      previewOwners.current.delete("terminal");
      setPreviewing((current) => (current?.target === "terminal" ? null : current));
      store.previewEnd(THEME_KEY, owner);
    }
  };
  const writeApp = (next: ThemeSpec | null) =>
    next ? store.set(APP_THEME_KEY, formatThemeSpec(next)) : store.reset(APP_THEME_KEY);
  const appPicker = (
    id: string,
    value: string | null,
    nullChoice: boolean,
    onPick: (name: string | null) => void | Promise<unknown>,
  ) => (
    <ThemePicker
      value={value}
      names={names}
      colors={colors}
      labelId={id}
      disabled={appDisabled}
      configLabel={text(appRow?.default_label) || t("settingsPage.theme.matchTerminal")}
      configColors={terminal}
      nullChoice={nullChoice}
      onPick={onPick}
      onPreview={previewApp}
      custom={custom}
      favorites={starred.favorites}
      onToggleFavorite={starred.toggle}
    />
  );
  const previewApp = (name: string | null, owner?: object) => {
    if (name) {
      previewOwners.current.set("app", owner ?? {});
      setPreviewing({ name, target: "app" });
      store.preview(APP_THEME_KEY, name, owner);
    } else if (!owner || previewOwners.current.get("app") === owner) {
      previewOwners.current.delete("app");
      setPreviewing((current) => (current?.target === "app" ? null : current));
      store.previewEnd(APP_THEME_KEY, owner);
    }
  };
  // Save an explicit follow mode after the terminal write succeeds: resetting would restore
  // an App Theme supplied by the active theme file.
  // A theme with it goes as one write (one reload), so the preview the click commits stays on screen:
  // two writes reloaded twice, the first ending the preview with the App Theme still unwritten, and
  // the app flashed back to the old App Theme between them (Leo 2026-12-11).
  const pickWholeApp = (specFor: (name: string | null) => ThemeSpec | null) => async (name: string | null) => {
    const next = specFor(name);
    if (next) return store.set(THEME_KEY, formatThemeSpec(next), [{ key: APP_THEME_KEY, value: "followTerminal" }]);
    const result = await write(null);
    if (!result.ok) return result;
    return store.set(APP_THEME_KEY, "followTerminal");
  };
  const paired = spec?.kind === "pair";
  const current = (side: "light" | "dark") => (spec ? themeFor(spec, side, fallbackName) : null);
  // A side's picker lists that side's schemes only (themeSides.ts); the single picker lists all.
  const picker = (
    id: string,
    value: string | null,
    specFor: (name: string | null) => ThemeSpec | null,
    side?: "light" | "dark",
  ) => (
    <ThemePicker
      value={value}
      names={side ? namesForSide(names, side) : names}
      colors={colors}
      labelId={id}
      disabled={disabled}
      configLabel={configLabel}
      configColors={configColors}
      onPick={wholeAppOn ? pickWholeApp(specFor) : (name) => write(specFor(name))}
      onPreview={previewTerminal}
      custom={custom}
      favorites={starred.favorites}
      onToggleFavorite={starred.toggle}
    />
  );
  const sideSpec =
    (side: "light" | "dark") =>
    (name: string | null): ThemeSpec => {
      const other = side === "light" ? "dark" : "light";
      const keep = current(other) ?? (other === "light" ? DEFAULT_LIGHT : DEFAULT_DARK);
      const chosen = name ?? (side === "light" ? DEFAULT_LIGHT : DEFAULT_DARK);
      return { kind: "pair", light: side === "light" ? chosen : keep, dark: side === "dark" ? chosen : keep };
    };
  const pickSide = (side: "light" | "dark") => (name: string | null) => write(sideSpec(side)(name));
  const report = app ? contrastReport(app) : [];
  const lowest = (token: string) =>
    Math.min(...report.filter((pair) => pair.token === token).map((pair) => pair.ratio)).toFixed(1);

  return (
    <div className="theme-studio" ref={load} data-card="theme">
      {terminal && app ? (
        <figure className="theme-hero">
          <ThemePreview
            theme={terminal}
            app={app}
            fontFamily={(valueOf(state, "terminal.fontFamily") as string | null) ?? null}
            label={t("settingsPage.theme.previewOf", terminal.name)}
          />
          <ThemeTokens
            theme={terminal}
            base={state.themeColors?.get(terminal.name) ?? terminal}
            edits={edits}
            others={state.themeColors?.values() ?? []}
            editable={
              !disabled && editsManaged === null && previewing === null && !!state.themeColors?.has(terminal.name)
            }
            onPreview={(token, color) => previewEdit(terminal.name, token, color)}
            onCommit={(token, color) => commitEdit(terminal.name, token, color)}
          />
          <figcaption className="theme-caption">
            <span className="theme-caption-name">{terminal.name}</span>
            <span className="theme-caption-contrast" data-contrast="">
              <Icon name="check" />
              {t("settingsPage.theme.contrast", lowest("text"), lowest("textSecondary"), lowest("accent"))}
            </span>
          </figcaption>
          <ThemeFiles
            base={terminal.name}
            disabled={disabled || previewing !== null}
            canSave={!!state.themeColors?.has(terminal.name)}
            onSaved={(name) => (paired ? pickSide(scheme)(name) : write({ kind: "single", name }))}
          />
        </figure>
      ) : null}
      <ThemeOverrides disabled={!state.connected} />
      <section className="group" data-theme-rows="">
        <div className="rows">
          {modeRow && <SettingRow row={modeRow} focused={focused === APPEARANCE_MODE_KEY} />}
          {names.length === 0 ? (
            // The app published no theme names: the plain setting row (a text field for the spec).
            <SettingRow row={row} focused={focused === THEME_KEY} />
          ) : (
            <>
              <StudioRow
                kind="match"
                settingKey={THEME_KEY}
                state={themeState}
                id={ids.match}
                title={t("settingsPage.theme.matchSystem")}
                help={t("settingsPage.theme.matchSystemHelp")}
                menu={themeMenu}
              >
                {/* One switch for both themes: on when either is a pair; turning it on or off sets
                    both (an app theme that follows the terminal's has no pair of its own to set). */}
                <Switch
                  checked={paired || appPaired}
                  disabled={disabled}
                  labelId={ids.match}
                  onToggle={(on) => {
                    if (paired !== on) void write(toggledPair(spec, on, scheme, fallbackName));
                    if (appSpec && !appDisabled && appPaired !== on)
                      void writeApp(toggledPair(appSpec, on, scheme, fallbackName));
                  }}
                />
              </StudioRow>
              {paired ? (
                (["light", "dark"] as const).map((side) => (
                  <StudioRow
                    key={side}
                    kind={side}
                    settingKey={THEME_KEY}
                    reveal={side === "light" && focused === THEME_KEY}
                    onRevealed={markRevealed}
                    id={ids[side]}
                    title={side === "light" ? t("settingsPage.theme.light") : t("settingsPage.theme.dark")}
                    menu={themeMenu}
                  >
                    {picker(ids[side], current(side), sideSpec(side), side)}
                  </StudioRow>
                ))
              ) : (
                <StudioRow
                  kind="single"
                  settingKey={THEME_KEY}
                  reveal={focused === THEME_KEY}
                  onRevealed={markRevealed}
                  id={ids.theme}
                  title={t("settingsPage.theme.terminal")}
                  help={t("settingsPage.theme.terminalHelp")}
                  menu={themeMenu}
                >
                  {picker(ids.theme, spec?.kind === "single" ? spec.name : null, (name) =>
                    name ? { kind: "single", name } : null,
                  )}
                </StudioRow>
              )}
              {appSpec && (
                <StudioRow
                  kind="whole-app"
                  settingKey={THEME_KEY}
                  id={ids.wholeApp}
                  title={t("settingsPage.theme.wholeApp")}
                  help={t("settingsPage.theme.wholeAppHelp")}
                  menu={themeMenu}
                >
                  <Switch
                    checked={wholeAppOn}
                    disabled={disabled || appDisabled}
                    labelId={ids.wholeApp}
                    onToggle={setWholeApp}
                  />
                </StudioRow>
              )}
            </>
          )}
          {rotateRow && names.length > 0 && (starred.favorites.length > 0 || focused === ROTATE_FAVORITES_KEY) && (
            // Rotation turns to the next starred theme, so it needs two of them.
            <SettingRow
              row={rotateRow}
              focused={focused === ROTATE_FAVORITES_KEY}
              inactive={starred.favorites.length < 2}
            />
          )}
          <ScopeOverrides />
          {appRow && names.length === 0 && <SettingRow row={appRow} focused={focused === APP_THEME_KEY} />}
          {appRow && names.length > 0 && (
            <>
              {appSpec?.kind === "pair" ? (
                (["light", "dark"] as const).map((side) => (
                  <StudioRow
                    key={side}
                    kind={`app-${side}`}
                    settingKey={APP_THEME_KEY}
                    state={side === "light" ? appState : undefined}
                    reveal={side === "light" && focused === APP_THEME_KEY}
                    onRevealed={markRevealed}
                    id={ids[`app-${side}`]}
                    title={side === "light" ? t("settingsPage.theme.light") : t("settingsPage.theme.dark")}
                    menu={appMenu}
                  >
                    {appPicker(ids[`app-${side}`], appSpec[side], false, (name) =>
                      name
                        ? writeApp(side === "light" ? { ...appSpec, light: name } : { ...appSpec, dark: name })
                        : undefined,
                    )}
                  </StudioRow>
                ))
              ) : (
                <StudioRow
                  kind="app"
                  settingKey={APP_THEME_KEY}
                  state={appState}
                  reveal={focused === APP_THEME_KEY}
                  onRevealed={markRevealed}
                  id={ids.app}
                  title={t("settingsPage.theme.app")}
                  help={text(appRow.summary)}
                  menu={appMenu}
                >
                  {appPicker(ids.app, appSpec?.kind === "single" ? appSpec.name : null, true, (name) =>
                    writeApp(name ? { kind: "single", name } : null),
                  )}
                </StudioRow>
              )}
            </>
          )}
          {accentRow && (
            <StudioRow
              kind="accent"
              settingKey={ACCENT_KEY}
              reveal={focused === ACCENT_KEY}
              onRevealed={markRevealed}
              id={ids.accent}
              title={text(accentRow.title)}
              help={text(accentRow.summary)}
              state={accentState}
              menu={accentMenu}
            >
              <AccentPicker
                value={typeof accentState.value === "string" ? accentState.value : String(accentRow.default ?? "")}
                choices={accents}
                labelId={ids.accent}
                label={text(accentRow.title)}
                disabled={!accentState.connected || !accentState.readable || accentState.managed !== null}
                onPick={(next) => (next === accentRow.default ? store.reset(ACCENT_KEY) : store.set(ACCENT_KEY, next))}
              />
            </StudioRow>
          )}
          {selectionRow && <SettingRow row={selectionRow} focused={focused === SELECTION_KEY} />}
          {highlightRow && <SettingRow row={highlightRow} focused={focused === HIGHLIGHT_COLOR_KEY} />}
          {themeFileRow && <SettingRow row={themeFileRow} focused={focused === THEME_FILE_KEY} />}
          {themeFileRow && (
            // Open Theme File: the host opens the active theme file in cmux's editor on the Settings
            // tab's right, writing one from the current look first when none is active (`cmux theme export`).
            <StudioRow
              kind="themeFileOpen"
              settingKey={THEME_FILE_KEY}
              id={ids.themeFileOpen}
              title={t("settingsPage.theme.file.open")}
              help={t("settingsPage.theme.file.openHelp")}
              menu={themeFileMenu}
            >
              <Button
                variant="ghost"
                type="button"
                className="link-button"
                disabled={!state.connected}
                data-theme-file-action="open"
                onClick={() => void store.openThemeFile()}
              >
                {t("settingsPage.theme.file.open")}
              </Button>
            </StudioRow>
          )}
          {doctorNoticeRow && <SettingRow row={doctorNoticeRow} focused={focused === DOCTOR_NOTICE_KEY} />}
        </div>
      </section>
    </div>
  );
}

/** Match System Appearance turned on or off: a pair from the theme in effect (the other side the
 * default of that side), or the single theme in effect. */
export function toggledPair(
  spec: ThemeSpec | null,
  on: boolean,
  scheme: "light" | "dark",
  fallback: string,
): ThemeSpec {
  const name = themeFor(spec, scheme, fallback);
  if (!on) return { kind: "single", name };
  return {
    kind: "pair",
    light: scheme === "light" ? name : DEFAULT_LIGHT,
    dark: scheme === "dark" ? name : DEFAULT_DARK,
  };
}

/** One row of the Theme section: title and help on the left, the control on the right, the same
 * layout as every SettingRow. */
function StudioRow({
  kind,
  settingKey,
  state,
  reveal = false,
  onRevealed,
  id,
  title,
  help,
  menu,
  children,
}: {
  kind: string;
  /** The key it edits: Up/Down, the Reset command and `?focus=` treat it as that setting's row. */
  settingKey: string;
  /** The key's state, on the key's first row only: its settings-file notice, why it is managed and
   * why its last write failed, as on every SettingRow. */
  state?: RowState;
  /** The row `?focus=` names: scrolled to with its control focused. */
  reveal?: boolean;
  onRevealed?(): void;
  id: string;
  title: string;
  help?: string;
  menu: ContextMenuItem[];
  children: ReactNode;
}) {
  return (
    <RowFrame
      settingKey={settingKey}
      kind={rowsByKey.get(settingKey)?.kind ?? "theme"}
      state={state}
      data-theme-row={kind}
      rowRef={
        reveal
          ? (node: HTMLDivElement | null) => {
              if (!node) return;
              revealRow(node);
              onRevealed?.();
            }
          : undefined
      }
    >
      <div className="row-main">
        <ContextMenu className="row-label" items={menu}>
          <div className="row-title" id={id}>
            {title}
          </div>
          {help && <div className="row-help">{help}</div>}
          {state && <RowStatus settingKey={settingKey} state={state} />}
        </ContextMenu>
        <div className="row-control">{children}</div>
      </div>
    </RowFrame>
  );
}
