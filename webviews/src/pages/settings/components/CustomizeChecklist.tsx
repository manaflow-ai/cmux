// Settings > Customize (Leo, 2026-11-22, ask-931361017e: "it should just be as easy as a click
// toggle"): every customization the page knows, one switch each, in one dense checklist. Groups:
// Experiments, Labs, the Customization Library's entries, the verified looks, and every other
// switch (collapsed, searchable). The rows come from the schema (customizeChecklist.ts); a setting
// writes through `store.set`, the ToggleEditor path, and is locked exactly where SettingRow locks it;
// a library entry or an installed look runs the library card's own `on`/`off`. A look that is not
// installed has no host op that installs it yet: its click opens the Customize chat with the
// install drafted (`store.askCmux`). A sidebar look (`sidebar.look`'s choices) is one switch each:
// on picks it, off resets the key to the default look. Opened by `#/settings/customize`.
// Recovery: opt-in groups offer Turn All Off. Default-on and managed settings stay unchanged;
// library and code entries use the library's own off operation. Native recovery remains available
// from the Customizations menu if a customization breaks this page.
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useId, useMemo, useRef, useState } from "react";
import { Input } from "../../../ui/Input";
import { categoryById, homes } from "../categories";
import { useDevBuild, useSettingsSelector, useStore } from "../context";
import {
  checklistGroups,
  filterGroups,
  setupEntryName,
  totals,
  SIDEBAR_LOOK_KEY,
  sidebarLookOf,
  toggleRowsByGroup,
  type ChecklistGroup,
  type ChecklistGroupId,
  type ChecklistItem,
} from "../customizeChecklist";
import { shippedLooks } from "../customizeLooks";
import { Switch } from "../editors/ToggleEditor";
import { Icon } from "../icons";
import type { LibraryRun, ManagedInfo } from "../ops";
import { schema } from "../schema";
import { turnOffTargets } from "./turnOffTargets";
import type { Standup } from "../ops";
import { LIBRARY_KEY, libraryQuery, STANDUP_KEY, standupQuery, type LibraryRead } from "../sectionQueries";
import { Button } from "../../../ui/Button";
import { managedOf, managedText, valueOf } from "../store";
import { t } from "../strings";
import { copyTextResult } from "../../../agent-session/acpmux/conversation/clipboard";

/** How the checklist draws (gallery `settings.customize-checklist`). `rows`, the shipped one, is a
 * dense list: switch, title, one help line. `chips` is a wrap of pill toggles (title only); `menu`
 * is a menu-like list with a check mark and no help line. */
export type ChecklistLayout = "rows" | "chips" | "menu";

const GROUP_TITLE: Record<ChecklistGroupId, string> = {
  code: "settingsPage.customizeChecklist.code",
  experiments: "settingsPage.customizeChecklist.experiments",
  labs: "settingsPage.customizeChecklist.labs",
  library: "settingsPage.customizeChecklist.library",
  looks: "settingsPage.customizeChecklist.looks",
  all: "settingsPage.customizeChecklist.all",
};

type ChecklistSlice = {
  connected: boolean;
  readable: boolean;
  keys: readonly string[];
  values: readonly unknown[];
  managed: readonly (ManagedInfo | null)[];
};

function sameChecklistSlice(a: ChecklistSlice, b: ChecklistSlice): boolean {
  if (a.connected !== b.connected || a.readable !== b.readable || a.keys !== b.keys) return false;
  for (let i = 0; i < a.values.length; i += 1) {
    if (!Object.is(a.values[i], b.values[i]) || !Object.is(a.managed[i], b.managed[i])) return false;
  }
  return true;
}

export function CustomizeChecklistCard() {
  const store = useStore();
  const devBuild = useDevBuild();
  const rows = useMemo(() => {
    const shown = (row: (typeof schema.rows)[number]) => {
      const home = homes.get(row.key);
      return home !== undefined && (devBuild || !categoryById(home.category).devOnly);
    };
    const look = schema.rows.find((row) => row.key === SIDEBAR_LOOK_KEY);
    return {
      ...toggleRowsByGroup(schema.rows, shown),
      sidebarLook: look && shown(look) ? look : null,
    };
  }, [devBuild]);
  const { watchedKeys, keyIndex } = useMemo(() => {
    const keys: string[] = [];
    for (const row of rows.experiments) keys.push(row.key);
    for (const row of rows.labs) keys.push(row.key);
    for (const row of rows.all) keys.push(row.key);
    if (rows.sidebarLook) keys.push(rows.sidebarLook.key);
    return { watchedKeys: keys, keyIndex: new Map(keys.map((key, index) => [key, index])) };
  }, [rows]);
  const slice = useSettingsSelector(
    (s): ChecklistSlice => ({
      connected: s.connected,
      readable: s.readable,
      keys: watchedKeys,
      values: watchedKeys.map((key) => valueOf(s, key)),
      managed: watchedKeys.map((key) => managedOf(s, key)),
    }),
    sameChecklistSlice,
  );
  const queryClient = useQueryClient();
  const library = useQuery(libraryQuery(store));
  const standup = useQuery(standupQuery(store));
  const [busy, setBusy] = useState(false);
  const working = useRef(false);
  const [refusal, setRefusal] = useState<string | null>(null);
  const [query, setQuery] = useState("");
  const groups = checklistGroups({
    rows,
    value: (key) => {
      const idx = keyIndex.get(key);
      return idx !== undefined ? slice.values[idx] : valueOf(store.getSnapshot(), key);
    },
    locked: (key) => {
      const idx = keyIndex.get(key);
      const managed = idx !== undefined ? slice.managed[idx] : managedOf(store.getSnapshot(), key);
      if (managed) return managedText(managed);
      if (busy) return t("settingsPage.customizeChecklist.busy");
      if (!slice.connected || !slice.readable) return t("settingsPage.customizeChecklist.connecting");
      return null;
    },
    library: library.data?.library ?? null,
    libraryLocked: busy ? t("settingsPage.customizeChecklist.busy") : null,
    looks: shippedLooks(),
    sidebarLook: rows.sidebarLook,
    standup: standup.data ?? null,
  });
  // The library card's run: drop a list read on its way before and after the change, so an older
  // listing never draws over it (CustomizeLibraryCard `run`).
  const changeLibrary = async (change: LibraryRun) => {
    await queryClient.cancelQueries({ queryKey: LIBRARY_KEY });
    const answer = await store.customizeLibrary(change);
    await queryClient.cancelQueries({ queryKey: LIBRARY_KEY });
    if (answer.library)
      queryClient.setQueryData<LibraryRead>(LIBRARY_KEY, {
        library: answer.library,
        refusal: null,
      });
    void queryClient.invalidateQueries({ queryKey: STANDUP_KEY });
    return answer.refusal;
  };
  const runChanges = async (changes: (() => Promise<string | null>)[]) => {
    if (working.current) return;
    working.current = true;
    setBusy(true);
    setRefusal(null);
    let firstFailure: string | null = null;
    try {
      for (const change of changes) {
        try {
          const failure = await change();
          firstFailure ??= failure;
        } catch {
          firstFailure ??= t("settingsPage.writeFailed");
        }
      }
      setRefusal(firstFailure);
    } finally {
      working.current = false;
      setBusy(false);
    }
  };
  const runLibrary = (change: LibraryRun) => runChanges([() => changeLibrary(change)]);
  const looks = shippedLooks();
  const onToggle = (item: ChecklistItem, on: boolean) => {
    const sidebarLook = sidebarLookOf(item);
    if (sidebarLook !== null)
      return void (on ? store.set(SIDEBAR_LOOK_KEY, sidebarLook) : store.reset(SIDEBAR_LOOK_KEY));
    if (item.group === "library" || item.group === "code")
      return void runLibrary({ verb: on ? "on" : "off", name: item.id.slice(8) });
    if (item.group === "looks") {
      const look = looks.find((each) => `look:${each.id}` === item.id);
      if (!look) return;
      if (item.installs)
        return void store.askCmux(t("settingsPage.customizeChecklist.installDraft", look.name, look.reference));
      return void runLibrary({ verb: on ? "on" : "off", name: setupEntryName(look.id) });
    }
    void store.set(item.id, on);
  };
  const onTurnAllOff = (group: ChecklistGroup) =>
    runChanges(
      turnOffTargets(group).map((item) => async () => {
        if (group.id === "library" || group.id === "code")
          return changeLibrary({ verb: "off", name: item.id.slice(8) });
        const result = await store.set(item.id, false);
        return result.ok ? null : t("settingsPage.writeFailed");
      }),
    );
  return (
    <CustomizeChecklistView
      groups={groups}
      query={query}
      onQuery={setQuery}
      onToggle={onToggle}
      onTurnAllOff={(group) => void onTurnAllOff(group)}
      refusal={refusal}
      standup={standup.data ?? null}
    />
  );
}

export function CustomizeChecklistView({
  groups,
  query,
  onQuery,
  onToggle,
  onTurnAllOff,
  refusal = null,
  layout = "rows",
  allOpen: allOpenAtFirst = false,
  standup = null,
  standupOpen: standupOpenAtFirst = false,
}: {
  groups: readonly ChecklistGroup[];
  query: string;
  onQuery: (query: string) => void;
  onToggle: (item: ChecklistItem, on: boolean) => void;
  /** Turns every opt-in switch of the group off (``turnOffTargets``); no button when absent. */
  onTurnAllOff?: (group: ChecklistGroup) => void;
  refusal?: string | null;
  layout?: ChecklistLayout;
  allOpen?: boolean;
  /** `cmux customize library standup`; null (an older host) hides the Standup button. */
  standup?: Standup | null;
  standupOpen?: boolean;
}) {
  const searchId = useId();
  const [allOpen, setAllOpen] = useState(allOpenAtFirst);
  const [standupOpen, setStandupOpen] = useState(standupOpenAtFirst);
  const shown = filterGroups(groups, query);
  const searching = query.trim() !== "";
  const summary = totals(groups);
  const active = groups.flatMap((group) => group.items).filter((item) => item.on);
  return (
    <section className="group" data-card="customizeChecklist" data-checklist-layout={layout} id="customize-checklist">
      <div className="checklist-title-row">
        <h3 className="group-title">{t("settingsPage.customizeChecklist.title")}</h3>
        {standup && standup.lines.length > 0 && (
          <Button
            variant="ghost"
            size="sm"
            className="button"
            aria-expanded={standupOpen}
            data-checklist-action="standup"
            onClick={() => setStandupOpen(!standupOpen)}
          >
            {t("settingsPage.customizeChecklist.standup")}
          </Button>
        )}
      </div>
      {standupOpen && standup && <StandupPanel standup={standup} />}
      <div className="customize-overview" data-customize-overview="">
        <div className="customize-overview-head">
          <span className="customize-overview-title">{t("settingsPage.customizeChecklist.title")}</span>
          <span className="customize-overview-count" data-customize-active-count="">
            {t("settingsPage.customizeChecklist.count", String(summary.on), String(summary.total))}
          </span>
        </div>
        {active.length > 0 && (
          <div
            className="customize-active-items"
            data-customize-active=""
            aria-label={t("settingsPage.customizeChecklist.title")}
          >
            {active.map((item) => {
              const locked = item.locked !== null;
              return (
                <button
                  type="button"
                  className="customize-active-item"
                  data-customize-active-item={item.id}
                  aria-pressed="true"
                  disabled={locked}
                  title={item.locked ?? (item.detail || item.help || undefined)}
                  key={item.id}
                  onClick={() => onToggle(item, false)}
                >
                  <Icon name="check" />
                  <span>{item.title}</span>
                </button>
              );
            })}
          </div>
        )}
      </div>
      <label className="search checklist-search" htmlFor={searchId}>
        <Icon name="search" />
        <Input
          id={searchId}
          className="field search-input"
          type="search"
          value={query}
          placeholder={t("settingsPage.customizeChecklist.search")}
          aria-label={t("settingsPage.customizeChecklist.search")}
          spellCheck={false}
          onChange={(event) => onQuery(event.currentTarget.value)}
          onKeyDown={(event) => {
            if (event.key === "Escape" && query) {
              event.preventDefault();
              onQuery("");
            }
          }}
        />
      </label>
      {refusal && (
        <div className="row-help checklist-refusal" role="alert">
          {refusal}
        </div>
      )}
      {searching && shown.length === 0 && (
        <div className="row-help checklist-empty">{t("settingsPage.customizeChecklist.noMatch", query.trim())}</div>
      )}
      {shown.map((group) => {
        // Search narrows rows, while the count and recovery action still cover the whole group.
        const recoveryGroup = groups.find((each) => each.id === group.id)!;
        const collapsible = group.id === "all" && !searching;
        const open = !collapsible || allOpen;
        return (
          <div className="checklist-group" data-checklist-group={group.id} key={group.id}>
            <div className="checklist-head">
              {collapsible ? (
                <Button
                  bare
                  type="button"
                  className="checklist-toggle-all"
                  aria-expanded={open}
                  onClick={() => setAllOpen(!open)}
                >
                  <Icon name="chevron" />
                  <span className="checklist-group-title">{t(GROUP_TITLE[group.id])}</span>
                </Button>
              ) : (
                <span className="checklist-group-title">{t(GROUP_TITLE[group.id])}</span>
              )}
              <span className="checklist-head-trailing">
                {onTurnAllOff && turnOffTargets(recoveryGroup).length > 0 && (
                  <Button
                    bare
                    className="link-button checklist-turn-off"
                    data-checklist-turn-off={group.id}
                    onClick={() => onTurnAllOff(recoveryGroup)}
                  >
                    {t("settingsPage.customizeChecklist.turnAllOff")}
                  </Button>
                )}
                <span className="checklist-count" data-checklist-count="">
                  {t("settingsPage.customizeChecklist.count", String(group.on), String(group.total))}
                </span>
              </span>
            </div>
            {open &&
              (group.items.length === 0 ? (
                <div className="row-help checklist-empty">{t("settingsPage.customizeChecklist.none")}</div>
              ) : (
                <div className={layout === "chips" ? "checklist-chips" : "checklist-items"}>
                  {group.items.map((item) => (
                    <ChecklistRow key={item.id} item={item} layout={layout} onToggle={onToggle} />
                  ))}
                </div>
              ))}
          </div>
        );
      })}
    </section>
  );
}

/** Leo, 2026-11-23: "a list of prs or repos whatever that i can just present with standup". The
 * CLI's lines as they read out loud, each with its link, and Copy for the whole Markdown. */
export function StandupPanel({ standup }: { standup: Standup }) {
  const [copied, setCopied] = useState(false);
  const [copyFailed, setCopyFailed] = useState(false);
  return (
    <div className="checklist-standup" data-checklist-standup="">
      <div className="checklist-head">
        <span className="checklist-group-title">{t("settingsPage.customizeChecklist.standup")}</span>
        <span className="checklist-count">
          {t("settingsPage.customizeChecklist.count", String(standup.on), String(standup.lines.length))}
        </span>
        <Button
          variant="ghost"
          size="sm"
          className="button"
          data-checklist-action="copyStandup"
          onClick={() => {
            setCopyFailed(false);
            void copyTextResult(standup.text).then((ok) => {
              setCopied(ok);
              setCopyFailed(!ok);
            });
          }}
        >
          {t(
            copyFailed
              ? "inspector.copyFailed"
              : copied
                ? "settingsPage.customizeChecklist.copied"
                : "settingsPage.customizeChecklist.copy",
          )}
        </Button>
      </div>
      <ul className="checklist-standup-lines selectable">
        {standup.lines.map((line) => (
          <li key={line.name} data-standup-line={line.name} data-on={line.on ? "" : undefined}>
            <span className="checklist-mark-icon" aria-hidden="true">
              {line.on ? <Icon name="check" /> : null}
            </span>
            <span className="row-title">
              {line.link ? (
                <a href={line.link} target="_blank" rel="noreferrer">
                  {line.title}
                </a>
              ) : (
                line.title
              )}
            </span>
            <span className="row-help"> {line.status}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

function ChecklistRow({
  item,
  layout,
  onToggle,
}: {
  item: ChecklistItem;
  layout: ChecklistLayout;
  onToggle: (item: ChecklistItem, on: boolean) => void;
}) {
  const labelId = useId();
  const locked = item.locked !== null;
  const help = item.locked ?? (item.help || (item.installs ? t("settingsPage.customizeChecklist.installHint") : ""));
  const hover = item.detail && item.detail !== help ? item.detail : undefined;
  if (layout === "chips" || layout === "menu") {
    return (
      <button
        type="button"
        className={layout === "chips" ? "checklist-chip" : "checklist-menu-item"}
        data-checklist-item={item.id}
        aria-pressed={item.on}
        disabled={locked}
        // tooltip-allow: a chip shows only its title; the lock reason or the detail shows nowhere else
        title={item.locked ?? (item.detail || help || undefined)}
        onClick={() => onToggle(item, !item.on)}
      >
        <span className="checklist-mark-icon" aria-hidden="true">
          {item.on ? <Icon name="check" /> : item.installs ? <Icon name="plus" /> : null}
        </span>
        <span className="row-title">{item.title}</span>
        {locked && <Icon name="lock" />}
      </button>
    );
  }
  return (
    <div className="checklist-row" data-checklist-item={item.id} data-locked={locked ? "" : undefined}>
      {/* tooltip-allow: the detail, when it differs from the help line, shows nowhere else */}
      <div className="checklist-text" title={hover}>
        <span className="row-title" id={labelId}>
          {item.title}
          {locked && <Icon name="lock" />}
        </span>
        {help && <span className="row-help checklist-help">{help}</span>}
      </div>
      {item.installs ? (
        <Button
          bare
          type="button"
          className="checklist-install"
          aria-labelledby={labelId}
          onClick={() => onToggle(item, true)}
        >
          {t("settingsPage.customizeChecklist.install")}
        </Button>
      ) : (
        <Switch checked={item.on} disabled={locked} labelId={labelId} onToggle={(next) => onToggle(item, next)} />
      )}
    </div>
  );
}
