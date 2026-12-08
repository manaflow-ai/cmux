// Right column of the 3-column model picker: Reasoning effort levels, Provider offers, and Fast switch.
// Always derives strictly from the resolved highlighted `focus` model — never from an independent index.
import React from "react";
import { DrivenRow } from "../../../ui/DrivenList";
import type { Choice } from "../composerPickerModel";
import { useT } from "../i18n";
import { UsedMark } from "../QuickModelMenu";
import type { QuickModel, UsedLook } from "../quickModelMenuModel";
import { CheckIcon } from "./Avatar";
import { markFades } from "./avatarUtils";
import { tuneKeyOf, type ShownSettings, type TuneRow } from "./pickerSession";

export function ModelSettingsColumn({
  focus,
  focused,
  locked,
  focusOff,
  canLandEffort,
  ladder,
  offers,
  runningOffer,
  fastShown,
  setting,
  activeTuneKey,
  used,
  currentModel,
  currentFamily,
  onPickLevel,
  onPickOffer,
  onToggleFast,
}: {
  focus: QuickModel | undefined;
  focused: boolean;
  locked: boolean;
  focusOff: boolean;
  canLandEffort: boolean;
  ladder: readonly Choice[];
  offers: readonly (QuickModel & { provider: string })[];
  runningOffer: (QuickModel & { provider: string }) | undefined;
  fastShown: boolean;
  setting: ShownSettings | undefined;
  activeTuneKey: string | null;
  used: UsedLook | undefined;
  currentModel: string | undefined;
  currentFamily: string | undefined;
  onPickLevel(choiceId: string, tuneKey: string): void;
  onPickOffer(offer: QuickModel & { provider: string }, tuneKey: string): void;
  onToggleFast(tuneKey: string): void;
}) {
  const t = useT();
  const level = setting?.effort;
  const levelChosen = !!setting?.chosen;
  const fastOn = !!setting?.fast;
  const named = setting?.named;

  const renderTuneRow = (
    row: TuneRow,
    checked: boolean,
    disabled: boolean,
    onClick: () => void,
    body: React.ReactNode,
    kind: "radio" | "switch" = "radio",
    title?: string,
    lit = false,
  ) => {
    const key = tuneKeyOf(row);
    return (
      <DrivenRow
        key={key}
        kind={kind}
        aria-checked={checked}
        aria-disabled={disabled ? true : undefined}
        className="acpmux-cols-row"
        data-hl={focused && activeTuneKey === key ? "" : undefined}
        // The level or Fast a search named: Enter lands it (`named`).
        data-named={lit ? "" : undefined}
        title={title}
        onPick={() => {
          if (disabled) return;
          // A level, provider or Fast lands at once; the menu stays open (#50998).
          onClick();
        }}
      >
        {body}
      </DrivenRow>
    );
  };

  return (
    <>
      {/* The effort column always heads with Reasoning (Lucas 2026-11-12), in the search row. */}
      <div className="acpmux-cols-caption acpmux-cols-tune-head" aria-hidden="true">
        {t("picker.reasoning")}
      </div>
      <div
        className="acpmux-cols-list acpmux-cols-tune"
        data-col-focus={focused ? "" : undefined}
        data-locked={locked ? "" : undefined}
        aria-label={t("picker.reasoning")}
      >
        <div
          className="acpmux-cols-tune-scroll"
          data-cmux-card-scroll=""
          data-cmux-scroll-only=""
          onScroll={(event) => markFades(event.currentTarget)}
        >
          {focus && (
            <>
              {ladder.length === 0 && (
                <div className="acpmux-cols-row acpmux-cols-none" aria-disabled="true">
                  <span className="acpmux-cols-name">{t("picker.effortNone")}</span>
                </div>
              )}
              {ladder.map((choice) => {
                const row: TuneRow = { kind: "level", choice };
                const key = tuneKeyOf(row);
                return renderTuneRow(
                  row,
                  levelChosen && choice.id === level,
                  focusOff || !canLandEffort,
                  () => onPickLevel(choice.id, key),
                  <>
                    <span className="acpmux-cols-name">{choice.name}</span>
                    <span className="acpmux-cols-check">
                      {levelChosen && choice.id === level && <CheckIcon />}
                    </span>
                  </>,
                  "radio",
                  undefined,
                  !!named?.effort && choice.id === named.effort,
                );
              })}
              {offers.length > 0 && <div className="acpmux-cols-caption">{t("picker.provider")}</div>}
              {offers.map((offer) => {
                const row: TuneRow = { kind: "offer", offer };
                const key = tuneKeyOf(row);
                return renderTuneRow(
                  row,
                  offer === runningOffer,
                  focusOff || !!offer.disabled,
                  () => onPickOffer(offer, key),
                  <>
                    <span className="acpmux-cols-name acpmux-cols-provider">{offer.provider}</span>
                    <span className="acpmux-cols-check">
                      {offer === runningOffer ? (
                        <CheckIcon />
                      ) : used && offer.id === currentModel && focus.family === currentFamily ? (
                        <UsedMark look={used} />
                      ) : null}
                    </span>
                  </>,
                  "radio",
                  `${offer.provider} · ${offer.id}`,
                );
              })}
            </>
          )}
        </div>
        {focus && fastShown && (
          <div className="acpmux-cols-tune-foot">
            {renderTuneRow(
              { kind: "fast" },
              fastOn,
              focusOff,
              () => onToggleFast("fast"),
              <>
                <span className="acpmux-cols-name">{t("picker.chipFast")}</span>
                <span className="acpmux-cols-switch" data-on={fastOn ? "" : undefined} aria-hidden="true" />
              </>,
              "switch",
              undefined,
              !!named?.fast,
            )}
          </div>
        )}
      </div>
    </>
  );
}
