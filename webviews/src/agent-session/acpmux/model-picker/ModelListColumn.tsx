// Middle column of the 3-column model picker: setup banner, Cloud/install/login action rows,
// and virtualized model rows (ModelRowWindow). No imperative FLIP transforms — rows never overlap
// or drift from their layout slots.
import React, { useCallback, useLayoutEffect } from "react";
import { AgentMark } from "../../shared/AgentMark";
import { Button } from "../../../ui/Button";
import { DrivenList, DrivenRow } from "../../../ui/DrivenList";
import type { ListCommand } from "../../../ui/keyStyle";
import { ClaudeConnectRow } from "../ClaudeConnectRow";
import { WaitSpinner } from "../conversation/WaitSpinner";
import { useT } from "../i18n";
import { nameLineWidth } from "../modelMenuWidth";
import { ModelRowWindow } from "../ModelRowWindow";
import { StarIcon, UsedMark } from "../QuickModelMenu";
import type { QuickFamily, QuickMenu, QuickModel, UsedLook } from "../quickModelMenuModel";
import { CheckIcon } from "./Avatar";
import { markFades } from "./avatarUtils";
import type { RailTabEntry } from "./HarnessRail";
import { modelKeyOf } from "./pickerSession";

export interface ModelGroupEntry {
  id: string;
  name: string;
  note?: string;
  rows: QuickModel[];
}

type InstantTextComponent = React.ComponentType<{
  className: string;
  title: string;
  instant?: boolean;
  children: React.ReactNode;
}>;

export function ModelListColumn({
  modelsListElement,
  onListElement,
  setup,
  shown,
  shownTab,
  list,
  groups,
  rows,
  twins,
  stars,
  query,
  tab,
  hl,
  focused,
  locked,
  used,
  marksKey,
  isChosen,
  isRunning,
  onPickModel,
  onListCommand,
  onCloseMenu,
  TitleText,
}: {
  modelsListElement: HTMLDivElement | null;
  onListElement(element: HTMLDivElement | null): void;
  setup: QuickMenu["setup"];
  shown: QuickFamily | undefined;
  shownTab: RailTabEntry | undefined;
  list: readonly QuickFamily[];
  groups: readonly ModelGroupEntry[] | undefined;
  rows: readonly QuickModel[];
  twins: ReadonlySet<QuickModel>;
  stars: NonNullable<QuickMenu["families"]>["stars"];
  query: string;
  tab: string | undefined;
  hl: number;
  focused: boolean;
  locked: boolean;
  used: UsedLook | undefined;
  marksKey: string;
  isChosen(model: QuickModel): boolean;
  isRunning(model: QuickModel): boolean;
  onPickModel(model: QuickModel): void;
  onListCommand(command: ListCommand, event: React.KeyboardEvent<HTMLDivElement>): boolean | void;
  onCloseMenu(): void;
  TitleText: InstantTextComponent;
}) {
  const t = useT();

  // Measure whether each drawn row leaves room for the hover star without covering the check or name.
  const markStarRooms = useCallback((container: HTMLElement | null) => {
    if (!container) return;
    const marks = [...container.querySelectorAll<HTMLElement>(".acpmux-cols-row")].flatMap((row) => {
      const star = row.querySelector<HTMLElement>(":scope > .acpmux-cols-star");
      if (!star) return [];
      const check = row.querySelector<HTMLElement>(":scope > .acpmux-cols-check");
      const text = row.querySelector<HTMLElement>(":scope > :is(.acpmux-cols-name, .acpmux-cols-text)");
      const name = text?.matches(".acpmux-cols-name") ? text : text?.querySelector<HTMLElement>(".acpmux-cols-name");
      if (!text) return [{ row, name, cover: undefined }];
      const style = row.ownerDocument.defaultView?.getComputedStyle(row);
      const end = row.getBoundingClientRect().right - Number.parseFloat(style?.paddingRight ?? "0");
      const gap = Number.parseFloat(style?.columnGap ?? "0") || 0;
      const mark = check?.firstElementChild?.getBoundingClientRect().width ?? 0;
      const view = row.ownerDocument.defaultView;
      let between = 0;
      for (const child of row.children) {
        if (child === text || child === check || child === star || !(child instanceof HTMLElement)) continue;
        const childStyle = view?.getComputedStyle(child);
        if (childStyle?.position === "absolute" || childStyle?.display === "none") continue;
        between += gap + child.getBoundingClientRect().width;
      }
      const need =
        text.getBoundingClientRect().left +
        nameLineWidth(name ?? text) +
        between +
        (mark ? gap + mark + gap * 2 : 0) +
        star.getBoundingClientRect().width;
      const cover = need <= end ? undefined : mark ? "check" : "name";
      return [{ row, name, cover }];
    });
    for (const { row, name, cover } of marks) {
      if (cover) row.dataset.starCover = cover;
      else delete row.dataset.starCover;
      if (name) name.toggleAttribute("data-tooltip-force", cover === "name");
    }
  }, []);

  useLayoutEffect(() => {
    const container = modelsListElement;
    if (!container || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => markStarRooms(container));
    observer.observe(container);
    return () => observer.disconnect();
  }, [modelsListElement, markStarRooms]);

  type Entry = { group: ModelGroupEntry } | { model: QuickModel; index: number };
  const entries: Entry[] = groups
    ? groups.flatMap((group, at) => {
        const start = groups.slice(0, at).reduce((count, each) => count + each.rows.length, 0);
        return [{ group }, ...group.rows.map((model, offset) => ({ model, index: start + offset }))];
      })
    : rows.map((model, index) => ({ model, index }));

  const items = entries.map((entry) =>
    "group" in entry ? { key: `group\u0000${entry.group.id}`, group: true } : { key: modelKeyOf(entry.model) },
  );
  const focusItem = hl < 0 ? -1 : entries.findIndex((entry) => "index" in entry && entry.index === hl);

  const renderEntry = (at: number) => {
    const entry = entries[at]!;
    if ("group" in entry) {
      const { group } = entry;
      return (
        <div key={`group\u0000${group.id}`} className="acpmux-cols-group" data-flip={`group\u0000${group.id}`}>
          <AgentMark agent={list.find((family) => family.id === group.rows[0]?.family)?.mark} size={12} />
          {group.name}
          {group.note && <span className="acpmux-cols-group-note">{group.note}</span>}
        </div>
      );
    }
    const { model, index } = entry;
    const key = modelKeyOf(model);
    const starred = stars?.has(model) ?? false;
    const running = isChosen(model);
    return (
      <DrivenRow
        key={key}
        data-flip={key}
        id={`acpmux-cols-model-${index}`}
        kind="option"
        aria-setsize={rows.length}
        aria-posinset={index + 1}
        aria-selected={running}
        aria-disabled={model.disabled ? true : undefined}
        className="acpmux-cols-row"
        data-tagged={model.tag ? "" : undefined}
        data-hl={index === hl ? "" : undefined}
        aria-description={model.hint ?? model.provider}
        onPick={() => onPickModel(model)}
      >
        {twins.has(model) ? (
          <span className="acpmux-cols-text">
            <TitleText className="acpmux-cols-name" title={model.name} instant>
              {model.name}
            </TitleText>
            <span className="acpmux-cols-id">{model.id}</span>
          </span>
        ) : (
          <TitleText className="acpmux-cols-name" title={model.name} instant>
            {model.name}
          </TitleText>
        )}
        {model.tag && (
          <TitleText className="acpmux-cols-tag" title={model.tagTitle ?? model.tag} instant>
            {model.tag}
          </TitleText>
        )}
        {stars && (
          <Button
            bare
            type="button"
            className="acpmux-cols-star"
            tabIndex={-1}
            data-on={starred ? "" : undefined}
            aria-pressed={starred}
            aria-label={`${t(starred ? "picker.unstar" : "picker.star")}: ${model.name}`}
            title={t(starred ? "picker.unstar" : "picker.star")}
            onPointerDown={(event) => event.preventDefault()}
            onClick={(event) => {
              event.stopPropagation();
              stars.toggle(model);
            }}
          >
            <StarIcon filled={starred} />
          </Button>
        )}
        <span className="acpmux-cols-check">
          {running ? <CheckIcon /> : used && isRunning(model) ? <UsedMark look={used} /> : null}
        </span>
      </DrivenRow>
    );
  };

  const tabEmpty = !query && !!shown && !shown.cloudSoon && rows.length === 0;

  return (
    <>
      {setup && (
        <div className="acpmux-cols-setup-wrap">
          <output className="acpmux-cols-setup" data-busy={setup.busy ? "" : undefined}>
            {setup.busy && <WaitSpinner size={12} className="acpmux-cols-setup-spinner" loading />}
            <span className="acpmux-cols-setup-text">
              <span>{setup.text}</span>
              {setup.detail && (
                <TitleText className="acpmux-cols-setup-detail" title={setup.detail}>
                  {setup.detail}
                </TitleText>
              )}
            </span>
            {setup.actions.map((action) => (
              <Button bare key={action.label} type="button" className="acpmux-cols-update-action" onClick={action.run}>
                {action.label}
              </Button>
            ))}
          </output>
          <hr className="acpmux-cols-sep" />
        </div>
      )}

      <DrivenList
        ref={onListElement}
        onListCommand={onListCommand}
        kind="listbox"
        label={t("picker.model")}
        className="acpmux-cols-list"
        data-cmux-card-scroll=""
        data-cmux-scroll-only=""
        onScroll={(event) => markFades(event.currentTarget)}
        data-col-focus={focused ? "" : undefined}
        data-locked={locked ? "" : undefined}
      >
        {!query && shown?.logIn && (locked || shown.cloudSoon || (shown.logInLabel && !shown.note)) && (
          <DrivenRow
            kind="button"
            className="acpmux-cols-row acpmux-cols-unlock"
            data-cloud-connect=""
            onPick={() => {
              onCloseMenu();
              shown.logIn?.();
            }}
          >
            <span className="acpmux-cols-name">{shown.logInLabel ?? t("harness.logIn")}</span>
            {shown.cloudSoon ? (
              <span className="acpmux-cols-detail" data-cloud-coming-soon="">
                {t("picker.cloud.comingSoon")}
              </span>
            ) : (
              (shown.cloudReason ?? shown.note) && (
                <span className="acpmux-cols-detail">{shown.cloudReason ?? shown.note}</span>
              )
            )}
          </DrivenRow>
        )}
        {!query && shown?.connect && (
          <DrivenRow
            kind="button"
            className="acpmux-cols-row acpmux-cols-connect"
            aria-disabled={shown.connect.connected || undefined}
            onPick={() => {
              if (shown.connect?.connected) return;
              onCloseMenu();
              shown.connect?.onConnect();
            }}
          >
            <ClaudeConnectRow
              name={shown.name}
              {...(shown.mark ? { mark: shown.mark } : {})}
              connected={shown.connect.connected}
            />
          </DrivenRow>
        )}
        {tabEmpty && (
          <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
            <span className="acpmux-cols-name">
              {shown.setUp
                ? t("harnesses.notInstalledNamed", { agent: shownTab?.name ?? shown.name })
                : (shown.note ?? (shown.starred ? t("picker.starredNone") : t("picker.noModelsYet")))}
            </span>
          </div>
        )}
        {!query && shown?.note && rows.length > 0 && shown.setUp && (
          <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
            <span className="acpmux-cols-name">
              {t("harnesses.notInstalledNamed", { agent: shownTab?.name ?? shown.name })}
            </span>
          </div>
        )}
        {!query && !locked && !shown?.cloudSoon && shown?.note && shown.logIn && (
          <DrivenRow
            kind="button"
            className="acpmux-cols-row"
            onPick={() => {
              onCloseMenu();
              shown.logIn?.();
            }}
          >
            <span className="acpmux-cols-name">{shown.logInLabel ?? t("harness.logIn")}</span>
          </DrivenRow>
        )}
        {!query && shown?.cloudSoon && !shown.logIn && (
          <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true" data-cloud-coming-soon="">
            <span className="acpmux-cols-name">{t("picker.cloud.comingSoon")}</span>
          </div>
        )}
        {!query && shown?.note && shown.setUp && (
          <DrivenRow
            kind="button"
            className="acpmux-cols-row"
            onPick={() => {
              onCloseMenu();
              shown.setUp?.();
            }}
          >
            <span className="acpmux-cols-name">{t("harnesses.install")}</span>
          </DrivenRow>
        )}
        <ModelRowWindow
          list={modelsListElement}
          items={items}
          focus={focusItem}
          followKey={`${tab}:${query}:${hl}`}
          resetKey={query}
          marksKey={marksKey}
          renderItem={renderEntry}
          onShown={markStarRooms}
        />
        {query && rows.length === 0 && (
          <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
            <span className="acpmux-cols-name">{t("picker.noMatches")}</span>
          </div>
        )}
      </DrivenList>
    </>
  );
}
