// l10n-allow-file: the Slots card's English copy until the backend serves it localized.
// Settings > Cloud > Slots (cmuxterm-hq RFD 0070 piece 4): the plan's slot count, the pooled awake-hour bar and the
// at-ceiling notice with its one setting. The card renders `slotsModel` (../slots.ts) and hands the choice to
// `onChoiceChange`; it writes nothing itself. Like SpendingCard it is in no Settings category yet (no server sends a
// slots read): gallery only (SlotsCard.gallery.tsx), so nothing changes for anyone until a later PR mounts it.
import { useId, useState } from "react";
import { Notice } from "../../../ui/Notice";
import { Select } from "../../../ui/Select";
import { type CeilingChoice, type SlotsModel, type SlotsStanding, slotsModel } from "../slots";

export type SlotsCardViewProps = {
  model: SlotsModel;
  busy?: boolean;
  onChoiceChange(choice: CeilingChoice): void;
};

/** The card with no store (the gallery): a choice applies to local state, the backend stand-in. */
export function SlotsCardDemo({ read }: { read: SlotsStanding }) {
  const [current, setCurrent] = useState(read);
  return (
    <SlotsCardView
      model={slotsModel(current, "en")}
      onChoiceChange={(choice) => setCurrent((before) => ({ ...before, ceiling_choice: choice }))}
    />
  );
}

// Segment colors: the accent first, then quieter shades of it, so the bar reads as one pool.
const SEGMENT_OPACITY = [1, 0.7, 0.5, 0.32];

export function SlotsCardView({ model, busy = false, onChoiceChange }: SlotsCardViewProps) {
  const choiceTitle = useId();
  const atCeiling = model.notice?.kind === "moved" || model.notice?.kind === "billing";
  return (
    <section className="group" data-card="slots" aria-busy={busy}>
      <h3 className="group-title">Slots</h3>
      {model.notice && (
        <div className="pb-2" data-slots-notice={model.notice.kind}>
          <Notice
            kind="warning"
            placement="inline"
            title={model.notice.title}
            message={model.notice.message}
            actions={[
              {
                id: "switch",
                label: model.notice.action.label,
                onSelect: () => onChoiceChange(model.notice!.action.choice),
              },
            ]}
          />
        </div>
      )}
      <div className="rows">
        <div className="row" data-slots-row="count">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">Agent slots</div>
              <div className="row-help">{model.slotsLabel}</div>
            </div>
            <div className="row-control flex items-center gap-1" aria-hidden="true" data-slots-dots="">
              {model.slotDots.map((held, index) => (
                <span
                  key={index}
                  className="inline-block h-2.5 w-2.5 rounded-full border border-[var(--accent)]"
                  style={{ background: held ? "var(--accent)" : "transparent" }}
                />
              ))}
            </div>
          </div>
        </div>
        <div className="row flex flex-col gap-1" data-slots-row="pool">
          <div className="row-title">Cloud pool</div>
          <div
            className="flex h-2 overflow-hidden rounded-sm bg-input"
            role="meter"
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={Math.round(model.fraction * 100)}
            aria-label={model.poolLabel}
            data-slots-pool={atCeiling ? "full" : "open"}
          >
            {model.segments.length > 0 ? (
              model.segments.map((segment, index) => (
                <span
                  key={segment.name}
                  title={segment.label}
                  className="h-full bg-[var(--accent)]"
                  style={{
                    width: `${segment.fraction * 100}%`,
                    opacity: SEGMENT_OPACITY[Math.min(index, SEGMENT_OPACITY.length - 1)],
                  }}
                />
              ))
            ) : (
              <span className="h-full bg-[var(--accent)]" style={{ width: `${model.fraction * 100}%` }} />
            )}
          </div>
          <span className="row-help">{model.poolLabel}</span>
          {model.segments.length > 0 && (
            <ul className="row-help m-0 flex list-none flex-wrap gap-x-3 p-0" data-slots-legend="">
              {model.segments.map((segment, index) => (
                <li key={segment.name} className="flex items-center gap-1">
                  <span
                    className="inline-block h-2 w-2 rounded-sm bg-[var(--accent)]"
                    style={{ opacity: SEGMENT_OPACITY[Math.min(index, SEGMENT_OPACITY.length - 1)] }}
                    aria-hidden="true"
                  />
                  {segment.label}
                </li>
              ))}
            </ul>
          )}
          <span className="row-help" style={{ whiteSpace: "normal" }}>
            {model.poolHelp}
          </span>
        </div>
        <div className="row" data-slots-row="ceiling">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title" id={choiceTitle}>
                At the ceiling
              </div>
              <div className="row-help" style={{ whiteSpace: "normal" }}>
                {model.choiceHelp}
              </div>
            </div>
            <div className="row-control" data-slots-choice={model.choice}>
              <Select
                label="At the ceiling"
                labelledBy={choiceTitle}
                value={model.choice}
                options={model.choiceOptions}
                disabled={busy}
                closeOnPick
                onChange={(value) => onChoiceChange(value === "continue" ? "continue" : "move_local")}
              />
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}
