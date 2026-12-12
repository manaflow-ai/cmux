// Debug Settings (cmux-page://cmux.debug-settings/, DEV and NIGHTLY builds): a sidebar of tunable
// sections with search, and the visible tunables under a toolbar with the exports and resets. The
// app owns every value and the view state (DebugSettingsModel); this file renders what it sends and
// turns clicks and plain keys into intents. Every row comes from the registry's data.
import { Fragment, useSyncExternalStore, type KeyboardEvent } from "react";
import { SplitEdge } from "../../ui/SplitEdge";
import type { Strings } from "../shared/i18n";
import type { DebugSettingsStore } from "./store";
import { TunableControlView } from "./TunableControl";
import { DEV_KNOBS_TITLE, DevKnobsHud, DevKnobsPanel, PresetBar, changedKnobCount, knobCount } from "./DevKnobs";
import { DEV_KNOBS_SELECTION, type DebugSettingsState, type HangsInfo, type TunableRow } from "./types";

/** `%lld` and `%@` placeholders of the shared Swift catalog, in order. */
export function fill(text: string, ...args: Array<string | number>): string {
  let next = 0;
  return text.replace(/%(?:\d+\$)?(?:lld|ld|d|@)|%%/g, (match) => (match === "%%" ? "%" : String(args[next++] ?? "")));
}

function plain(event: KeyboardEvent): boolean {
  return !event.metaKey && !event.ctrlKey && !event.altKey;
}

function title(state: DebugSettingsState, query: string, t: Strings["t"]): string {
  if (query.trim()) return `“${query}”`;
  if (state.selection === "all") return t("debugSettings.all");
  if (state.selection === "changed") return t("debugSettings.changed");
  if (state.selection === DEV_KNOBS_SELECTION && state.devKnobs) return DEV_KNOBS_TITLE;
  return state.sections.find((section) => section.id === state.selection)?.title ?? t("debugSettings.all");
}

function SidebarRow({
  label,
  count,
  changed,
  selected,
  onSelect,
  testId,
}: {
  label: string;
  count: number;
  changed: number;
  selected: boolean;
  onSelect(): void;
  testId: string;
}) {
  return (
    <button
      type="button"
      className="ds-sidebar-row"
      aria-current={selected ? "true" : undefined}
      onClick={onSelect}
      data-testid={testId}
    >
      <span className="ds-sidebar-label">{label}</span>
      {/* Always laid out, shown when the section holds changes: a change never reflows the sidebar. */}
      <span className="ds-dot" aria-hidden="true" data-visible={changed > 0 ? "true" : undefined} />
      <span className="ds-count">{count}</span>
    </button>
  );
}

function Row({ row, store, strings }: { row: TunableRow; store: DebugSettingsStore; strings: Strings }) {
  return (
    <div className="ds-row" data-testid={`ds.row.${row.key}`} data-changed={row.changed ? "true" : undefined}>
      <div className="ds-row-text">
        <div className="ds-row-label">
          <span className="ds-dot" aria-hidden="true" data-visible={row.changed ? "true" : undefined} />
          {row.label}
        </div>
        <div className="ds-row-key">{row.key}</div>
        {row.help ? <div className="ds-row-help">{row.help}</div> : null}
      </div>
      <div className="ds-row-control">
        <TunableControlView row={row} onChange={(value) => void store.setValue(row.key, value)} />
        <div className="ds-row-default">{row.default_text}</div>
        {row.relaunch_text ? (
          <div className="ds-row-relaunch" data-testid={`ds.relaunch.${row.key}`}>
            {row.relaunch_text}
          </div>
        ) : null}
      </div>
      <button
        type="button"
        className="ds-row-reset"
        title={strings.t("settingsWindow.reset")}
        aria-label={`${strings.t("settingsWindow.reset")} ${row.label}`}
        disabled={!row.changed}
        onClick={() => void store.reset({ key: row.key })}
        data-testid={`ds.reset.${row.key}`}
      >
        ↺
      </button>
    </div>
  );
}

/** The watchdog's recent hang files (newest first), under the Hangs section's toggle. */
function HangsCard({ hangs, store }: { hangs: HangsInfo; store: DebugSettingsStore }) {
  return (
    <section className="ds-card" aria-label={hangs.title} data-testid="ds.hangs">
      <div className="ds-hangs-head">
        <h2 className="ds-card-title">{hangs.title}</h2>
        <span className="ds-row-key">{hangs.folder}</span>
        <button
          type="button"
          className="ds-button"
          onClick={() => void store.revealHang()}
          data-testid="ds.hangs.folder"
        >
          {hangs.show_folder}
        </button>
      </div>
      <div className="ds-card-body">
        {hangs.items.length === 0 ? <p className="ds-none">{hangs.empty}</p> : null}
        {hangs.items.map((item) => (
          <div
            key={item.path}
            className="ds-row ds-hang"
            data-testid="ds.hang"
            data-ongoing={item.ongoing ? "true" : undefined}
          >
            <div className="ds-row-text">
              <div className="ds-row-label">
                {item.started_text}
                <span className="ds-hang-duration">{item.duration_text}</span>
              </div>
              {item.frames.map((frame, index) => (
                <div key={index} className="ds-hang-frame">
                  {frame}
                </div>
              ))}
            </div>
            <div className="ds-hang-actions">
              <button type="button" className="ds-button" onClick={() => void store.revealHang(item.path)}>
                {hangs.reveal}
              </button>
              <button type="button" className="ds-button" onClick={() => void store.copyHang(item.path)}>
                {hangs.copy}
              </button>
            </div>
          </div>
        ))}
      </div>
    </section>
  );
}

export function DebugSettingsPage({ store, strings }: { store: DebugSettingsStore; strings: Strings }) {
  const snap = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const { t } = strings;
  const state = snap.state;
  if (!state) {
    return (
      <div className="ds-page ds-empty" data-connection={snap.connection}>
        {snap.error ?? ""}
      </div>
    );
  }
  const devKnobs = state.devKnobs;
  if (devKnobs && state.view === "hud")
    return <DevKnobsHud devKnobs={devKnobs} store={store} error={snap.error} connection={snap.connection} />;
  const query = snap.query;
  const searching = query.trim() !== "";
  // Dev knobs (DEV builds): their own selection, drawn from the Rust catalog instead of the rows.
  const knobs = devKnobs && !searching && state.selection === DEV_KNOBS_SELECTION ? devKnobs : undefined;
  const section = state.sections.find((entry) => entry.id === state.selection);
  const searchKeys = (event: KeyboardEvent<HTMLInputElement>) => {
    if (plain(event) && event.key === "Escape" && query) {
      void store.setQuery("");
      event.preventDefault();
      event.stopPropagation();
    }
  };
  return (
    <div className="ds-page" data-connection={snap.connection}>
      <div className="ds-side">
        <nav className="ds-sidebar" aria-label={t("debugSettings.title")}>
          <div className="ds-search-box">
            <input
              type="search"
              className="ds-search"
              placeholder={t("debugSettings.search")}
              aria-label={t("debugSettings.search")}
              value={query}
              onChange={(event) => void store.setQuery(event.currentTarget.value)}
              onKeyDown={searchKeys}
              data-testid="ds.search"
            />
          </div>
          {devKnobs ? (
            <SidebarRow
              label={DEV_KNOBS_TITLE}
              count={knobCount(devKnobs)}
              changed={changedKnobCount(devKnobs)}
              selected={!searching && state.selection === DEV_KNOBS_SELECTION}
              onSelect={() => void store.select(DEV_KNOBS_SELECTION)}
              testId="ds.section.dev-knobs"
            />
          ) : null}
          <SidebarRow
            label={t("debugSettings.all")}
            count={state.total}
            changed={0}
            selected={!searching && state.selection === "all"}
            onSelect={() => void store.select("all")}
            testId="ds.section.all"
          />
          <SidebarRow
            label={t("debugSettings.changed")}
            count={state.changed}
            changed={0}
            selected={state.selection === "changed"}
            onSelect={() => void store.select("changed")}
            testId="ds.section.changed"
          />
          <hr className="ds-sidebar-separator" />
          {state.sections.map((entry) => (
            <SidebarRow
              key={entry.id}
              label={entry.title}
              count={entry.count}
              changed={entry.changed}
              selected={!searching && state.selection === entry.id}
              onSelect={() => void store.select(entry.id)}
              testId={`ds.section.${entry.id}`}
            />
          ))}
        </nav>
        {/* The sections' line is the split's divider and drags as one (ui/SplitEdge.tsx). */}
        <SplitEdge
          side="end"
          property="--debug-settings-sidebar-width"
          storageKey="cmux.debugSettings.sidebar.width"
          min={160}
          max={440}
        />
      </div>
      <main className="ds-main">
        <header className="ds-toolbar" data-titlebar="">
          {devKnobs ? <PresetBar devKnobs={devKnobs} store={store} /> : null}
          <div className="ds-title-row">
            <h1 className="ds-title">{title(state, query, t)}</h1>
            <span className="ds-title-count">
              {fill(t("debugSettings.count"), knobs ? knobCount(knobs) : state.visible)}
            </span>
          </div>
          {knobs ? null : (
            <div className="ds-actions">
              <button
                type="button"
                className="ds-button"
                onClick={() => void store.copy("json")}
                data-testid="ds.copyJSON"
              >
                {t("debugSettings.copyJSON")}
              </button>
              <button
                type="button"
                className="ds-button"
                onClick={() => void store.copy("swift")}
                data-testid="ds.copySwift"
              >
                {t("debugSettings.copySwift")}
              </button>
              {section ? (
                <button
                  type="button"
                  className="ds-button"
                  disabled={section.changed === 0}
                  onClick={() => void store.reset({ section: section.id })}
                  data-testid="ds.resetSection"
                >
                  {t("debugSettings.resetSection")}
                </button>
              ) : null}
              <button
                type="button"
                className="ds-button ds-destructive"
                disabled={state.changed === 0}
                onClick={() => void store.reset({ all: true })}
                data-testid="ds.resetAll"
              >
                {t("debugSettings.resetAll")}
              </button>
            </div>
          )}
          {state.notice || snap.error ? <output className="ds-notice">{snap.error ?? state.notice}</output> : null}
        </header>
        <div className="ds-scroll">
          {knobs ? <DevKnobsPanel devKnobs={knobs} store={store} strings={strings} /> : null}
          {knobs ? null : state.groups.length === 0 ? (
            <p className="ds-none">
              {state.selection === "changed" && !searching
                ? t("debugSettings.nothingChanged")
                : t("debugSettings.noResults")}
            </p>
          ) : null}
          {(knobs ? [] : state.groups).map((group) => (
            <Fragment key={group.id}>
              <section className="ds-card" aria-label={group.title}>
                <h2 className="ds-card-title">{group.title}</h2>
                <div className="ds-card-body">
                  {group.rows.map((row) => (
                    <Row key={row.key} row={row} store={store} strings={strings} />
                  ))}
                </div>
              </section>
              {state.hangs && group.id === state.hangs.section ? <HangsCard hangs={state.hangs} store={store} /> : null}
            </Fragment>
          ))}
          <p className="ds-footer">{t("debugSettings.footer")}</p>
        </div>
      </main>
    </div>
  );
}
