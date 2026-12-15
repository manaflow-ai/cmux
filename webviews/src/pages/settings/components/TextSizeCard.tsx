// Appearance > Text and Density's lead widget (Crafted Rows): precision stepped rail for Text size
// (appearance.metrics.chromeFontSize) and a 5-option segmented pill for Density (appearance.density).
// Both controls use native radio inputs so keyboard arrow navigation, VoiceOver and tests work
// natively. Standalone (embedded = false) keeps TextSizePicker for the Set Up cmux card.
import { useMemo } from "react";
import { TextSizePicker, type TextSizePickerLabels } from "../../../ui/TextSizePicker";
import { Tooltip } from "../../../ui/Tooltip";
import {
  ALL_PICKER_DENSITIES,
  DENSITY_BODY_POINTS,
  checkedStep,
  textSizeChoices,
  type AllPickerDensity,
} from "../../../ui/textSize";
import { shallowEqual, useSettingsSelector, useStore } from "../context";
import {
  CUSTOM_DENSITIES_KEY,
  CUSTOM_DENSITY_KEY,
  DEFAULT_DENSITY,
  DENSITY_KEY,
  TEXT_SIZE_KEY,
  customDensities,
  resolve,
} from "../density";
import { t } from "../strings";

const DENSITY_SHORT_LABELS: Record<AllPickerDensity, string> = {
  ultraCompact: "Ultra",
  compact: "Compact",
  cozy: "Default",
  comfortable: "Comfy",
  spacious: "Spacious",
};

export function textSizeLabels(embedded = false): TextSizePickerLabels {
  return {
    size: embedded ? "Text size" : t("settingsPage.textSize.size"),
    sizeHelp: embedded ? "Applies to sidebar, tabs, menus and chat. Terminals keep their own size." : undefined,
    density: t("settings.appearance.density"),
    densityHelp: embedded ? "Row height and breathing room across workspace chrome." : undefined,
    steps: {
      smaller: t("settingsPage.textSize.smaller"),
      default: t("settings.choice.default"),
      large: t("settingsPage.textSize.large"),
      larger: t("settingsPage.textSize.larger"),
      largest: t("settingsPage.textSize.largest"),
    },
    densities: {
      ultraCompact: t("settings.choice.ultraCompact"),
      compact: t("settings.choice.compact"),
      cozy: t("settings.choice.default"),
      comfortable: t("settings.choice.comfortable"),
      spacious: t("settings.choice.spacious"),
    },
  };
}

function formatPoints(points: number): string {
  return Number.isInteger(points) ? `${points} pt` : `${points.toFixed(1)} pt`;
}

export function TextSizeCard({ embedded = false }: { embedded?: boolean }) {
  const store = useStore();
  const { connected, readable, customDensitiesValue, customID, textSizeRow, densityRow } = useSettingsSelector(
    (state) => ({
      connected: state.connected,
      readable: state.readable,
      customDensitiesValue: state.rows.get(CUSTOM_DENSITIES_KEY)?.value,
      customID: state.rows.get(CUSTOM_DENSITY_KEY)?.value,
      textSizeRow: state.rows.get(TEXT_SIZE_KEY),
      densityRow: state.rows.get(DENSITY_KEY),
    }),
    shallowEqual,
  );
  const customs = useMemo(() => customDensities(customDensitiesValue), [customDensitiesValue]);
  const custom = typeof customID === "string" ? customs.find((item) => item.id === customID) : undefined;
  const density = custom?.id ?? ((densityRow?.value ?? DEFAULT_DENSITY) as string);
  // The steps are whole points over the density's own body text (Swift `DensityTokens.bodySize`).
  const body = custom ? resolve(custom).body : (DENSITY_BODY_POINTS[density] ?? DENSITY_BODY_POINTS.cozy!);
  const value = textSizeRow?.value;
  const numericValue = typeof value === "number" ? value : null;
  const sizeDisabled = !connected || !readable || Boolean(textSizeRow?.managed);
  const densityDisabled = !connected || !readable || Boolean(densityRow?.managed);
  const labels = textSizeLabels(embedded);

  if (embedded) {
    const choices = textSizeChoices(body);
    const checked = checkedStep(numericValue, body);
    const activePoints = numericValue ?? body;

    return (
      <div className="crafted-text-density" data-card="textSize">
        <div className="row" data-row-key={TEXT_SIZE_KEY}>
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">{labels.size}</div>
              <div className="row-help">Applies to sidebar, tabs, menus and chat.</div>
            </div>
            <div className="row-control">
              <div className="crafted-step-rail" role="radiogroup" aria-label={labels.size}>
                <span className="crafted-step-anchor crafted-step-anchor-sm" aria-hidden="true">
                  A
                </span>
                <div className="crafted-step-track">
                  {choices.map((choice) => {
                    const isChecked = checked === choice.step;
                    const stepPoints = choice.points ?? body;
                    const stepTitle = `${labels.steps[choice.step]} (${formatPoints(stepPoints)})`;
                    return (
                      <Tooltip
                        key={choice.step}
                        /* tooltip-allow: names the step and its point size */
                        label={stepTitle}
                      >
                        <label className="crafted-step-stop" data-on={isChecked ? "" : undefined}>
                          <input
                            type="radio"
                            className="crafted-sr-radio"
                            name="appearance-text-size"
                            value={choice.step}
                            data-text-size={choice.step}
                            aria-label={labels.steps[choice.step]}
                            checked={isChecked}
                            disabled={sizeDisabled}
                            onChange={() =>
                              void (choice.points === null
                                ? store.reset(TEXT_SIZE_KEY)
                                : store.set(TEXT_SIZE_KEY, choice.points))
                            }
                          />
                          <span className="crafted-step-dot" aria-hidden="true" />
                        </label>
                      </Tooltip>
                    );
                  })}
                </div>
                <span className="crafted-step-anchor crafted-step-anchor-lg" aria-hidden="true">
                  A
                </span>
                <span className="crafted-step-readout">{formatPoints(activePoints)}</span>
              </div>
            </div>
          </div>
        </div>

        <div className="row" data-row-key={DENSITY_KEY}>
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">{labels.density}</div>
              <div className="row-help">{labels.densityHelp}</div>
            </div>
            <div className="row-control">
              <div className="crafted-seg" role="radiogroup" aria-label={labels.density}>
                {ALL_PICKER_DENSITIES.map((id) => {
                  const isChecked = density === id;
                  const fullName = labels.densities[id] ?? id;
                  return (
                    <Tooltip
                      key={id}
                      /* tooltip-allow: full density name for short segmented label */
                      label={fullName}
                    >
                      <label className="crafted-seg-item" data-on={isChecked ? "" : undefined}>
                        <input
                          type="radio"
                          className="crafted-sr-radio"
                          name="appearance-density"
                          value={id}
                          data-density-choice={id}
                          aria-label={fullName}
                          checked={isChecked}
                          disabled={densityDisabled}
                          onChange={() => void store.set(DENSITY_KEY, id)}
                        />
                        <span>{DENSITY_SHORT_LABELS[id]}</span>
                      </label>
                    </Tooltip>
                  );
                })}
              </div>
            </div>
          </div>
        </div>
      </div>
    );
  }

  return (
    <section className="group text-size-card" data-card="textSize" aria-labelledby="text-size-card-title">
      <header className="text-size-card__head">
        <h2 className="group-title" id="text-size-card-title">
          {t("settings.appearance.textSize")}
        </h2>
      </header>
      <p className="text-size-card__detail">{t("settings.appearance.textSize.help")}</p>
      <TextSizePicker
        labels={labels}
        densities={ALL_PICKER_DENSITIES}
        value={numericValue}
        density={density}
        body={body}
        onSize={(points) => void (points === null ? store.reset(TEXT_SIZE_KEY) : store.set(TEXT_SIZE_KEY, points))}
        onDensity={(id) => void store.set(DENSITY_KEY, id)}
      />
    </section>
  );
}
