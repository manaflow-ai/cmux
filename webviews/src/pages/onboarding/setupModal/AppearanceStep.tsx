import { focusRoute } from "../../../ui/focusRoute";
import { useState, type MouseEvent } from "react";
import { Icon } from "../../../agent-session/acpmux/icons/Icon";
import { TextSizeRail } from "../../../ui/TextSizeRail";
import { DENSITY_BODY_POINTS, PICKER_DENSITIES } from "../../../ui/textSize";
import type { Strings } from "../../shared/i18n";
import { PreviewHeading } from "./SetupModalSteps";
import type { MakeItYoursBackground, MakeItYoursMaterial, MakeItYoursState } from "../ops";
import type { ChromeStyleId, SetupModalPayload } from "./types";

export type AppearanceEdit =
  | { field: "chromeStyle"; value: ChromeStyleId }
  | { field: "density"; value: string }
  | { field: "background"; value: string | null }
  | { field: "material"; value: MakeItYoursMaterial }
  | { field: "textSize"; value: number | null };

const CHROME_STYLES: readonly { id: ChromeStyleId; name: string; detail: string }[] = [
  { id: "flat", name: "Flat", detail: "One surface" },
  { id: "shell", name: "Shell", detail: "Inset panes" },
  { id: "connected-tab-sheet", name: "Tab sheet", detail: "Attached tabs" },
];

// Show the least blur first. An unset override displays as None.
const MATERIALS: { id: MakeItYoursMaterial; name: string }[] = [
  { id: "none", name: "None" },
  { id: "glass-clear", name: "Clear Glass" },
  { id: "glass", name: "Glass" },
  { id: "frosted", name: "Frosted" },
];

const PICKER_DENSITY_SET: ReadonlySet<string> = new Set(PICKER_DENSITIES);
const WINDOW_SIDEBAR_GUI = ["agent.chat", "terminal", "browser", "terminal"] as const;
const WINDOW_SIDEBAR_TERM = ["terminal", "terminal", "browser", "terminal"] as const;

function focusRadio(event: MouseEvent<HTMLInputElement>) {
  // macOS WebKit otherwise leaves focus on the page when a radio is clicked.
  focusRoute(event.currentTarget, "person", "select setup appearance", { preventScroll: true });
}

function WindowPreview({
  style,
  settings,
  background,
}: {
  style: ChromeStyleId;
  settings: MakeItYoursState;
  background?: MakeItYoursBackground;
}) {
  const chat = settings.workStyle === "gui";
  const src = background?.preview?.src;
  return (
    <div className="sm-window-well" aria-hidden="true">
      <div
        className="sm-window-preview"
        data-style={style}
        data-density={settings.density}
        data-material={src ? (settings.material ?? "none") : undefined}
      >
        {src && <img className="sm-window-art" alt="" src={src} />}
        <div className="sm-window-sidebar">
          <div className="sm-window-lights">
            <i />
            <i />
            <i />
          </div>
          {(chat ? WINDOW_SIDEBAR_GUI : WINDOW_SIDEBAR_TERM).map((icon, index) => (
            <div className="sm-window-line" key={index}>
              <Icon name={icon} size={12} />
              <i />
            </div>
          ))}
        </div>
        <div className="sm-window-tabs">
          <div>
            <Icon name={chat ? "agent.chat" : "terminal"} size={12} />
            <i />
          </div>
          <div>
            <Icon name="terminal" size={12} />
            <i />
          </div>
          <Icon name="action.add" size={12} />
        </div>
        <div className="sm-window-pane" />
      </div>
    </div>
  );
}

function Segments<Value extends string>({
  label,
  options,
  value,
  select,
  inherited = false,
}: {
  label: string;
  options: { id: Value; name: string }[];
  value: Value;
  select: (id: Value) => void;
  inherited?: boolean;
}) {
  return (
    <div className="sm-appearance-row">
      <span>{label}</span>
      <div role="radiogroup" aria-label={label} className="sm-segments">
        {options.map((option) => (
          <label key={option.id}>
            <input
              type="radio"
              name={label}
              aria-label={option.name}
              value={option.id}
              checked={option.id === value}
              onClick={(event) => {
                focusRadio(event);
                // An explicitly chosen default overrides the theme even when it already looks selected.
                if (inherited && option.id === value) select(option.id);
              }}
              onChange={() => select(option.id)}
            />
            {option.name}
          </label>
        ))}
      </div>
    </div>
  );
}

function featuredBackgrounds(backgrounds: MakeItYoursBackground[]): MakeItYoursBackground[] {
  const paintings: MakeItYoursBackground[] = [];
  const live: MakeItYoursBackground[] = [];
  for (let i = 0; i < backgrounds.length; i += 1) {
    const bg = backgrounds[i]!;
    if (bg.id.startsWith("shader:")) {
      if (live.length < 3) live.push(bg);
    } else if (bg.id !== "daily" && paintings.length < 11) {
      paintings.push(bg);
    }
  }
  const out: MakeItYoursBackground[] = [];
  const firstPaintings = Math.min(5, paintings.length);
  for (let i = 0; i < firstPaintings; i += 1) out.push(paintings[i]!);
  for (let i = 0; i < live.length && out.length < 11; i += 1) out.push(live[i]!);
  for (let i = firstPaintings; i < paintings.length && out.length < 11; i += 1) out.push(paintings[i]!);
  return out;
}

export function MakeItYoursStepPane({
  state,
  edit,
  strings,
}: {
  state: SetupModalPayload;
  edit: (change: AppearanceEdit) => void;
  strings: Strings;
}) {
  const m = state.makeItYours;
  // Use Settings' localized names. Keep a saved preset outside the usual three
  // available while trying other densities, so the user can switch back.
  const density = m.density || "cozy";
  const [openingDensity] = useState(density);
  const densities = m.densities.filter(
    (d) => d.id === openingDensity || d.id === density || PICKER_DENSITY_SET.has(d.id),
  );
  const backgrounds = featuredBackgrounds(m.backgrounds);
  const active = m.backgrounds.find((bg) => bg.id === m.background);
  const previewName = active
    ? active.name || (active.id === "daily" ? "Shuffle Paintings" : active.id)
    : m.background === null
      ? "None"
      : "Current background";
  const showBackgrounds = backgrounds.length > 0 || m.background !== null;
  const materialOptions =
    m.background !== null && m.materials.length > 0
      ? (() => {
          const allowed = new Set(m.materials);
          const out: { id: MakeItYoursMaterial; name: string }[] = [];
          for (let i = 0; i < MATERIALS.length; i += 1) {
            const option = MATERIALS[i]!;
            if (allowed.has(option.id)) out.push(option);
          }
          return out;
        })()
      : null;
  return (
    <div className="sm-content-stage sm-appearance-stage">
      <PreviewHeading title={strings.t("onboarding.setup.appearance.title")}>
        {strings.t("onboarding.setup.appearance.peek")}
      </PreviewHeading>
      <div className="sm-options-scroll">
        <div className="sm-appearance">
          <div
            className="sm-window-options"
            role="radiogroup"
            aria-label={strings.t("onboarding.imm.yours.windowStyle")}
          >
            {CHROME_STYLES.map((style) => (
              <label className="sm-window-choice" key={style.id}>
                <input
                  type="radio"
                  name="Window style"
                  aria-label={style.name}
                  aria-describedby={"sm-" + style.id}
                  value={style.id}
                  checked={state.chromeStyle === style.id}
                  onClick={focusRadio}
                  onChange={() => edit({ field: "chromeStyle", value: style.id })}
                />
                <WindowPreview style={style.id} settings={m} background={active} />
                <div className="sm-window-caption">
                  {style.name}
                  {style.id === state.chromeStyle && <Icon name="status.check" size={14} />}
                </div>
                <div id={"sm-" + style.id} className="sm-window-detail">
                  {style.detail}
                </div>
              </label>
            ))}
          </div>
          <div className="sm-appearance-controls">
            {densities.length > 1 && (
              <Segments
                label="Density"
                options={densities}
                value={density}
                select={(value) => edit({ field: "density", value })}
              />
            )}
            <TextSizeRail
              label={strings.t("onboarding.imm.yours.textSize")}
              showLabel
              body={DENSITY_BODY_POINTS[density] ?? DENSITY_BODY_POINTS.cozy}
              value={state.textSize}
              onSize={(value) => edit({ field: "textSize", value })}
            />
          </div>
          <div className="sm-appearance-label sm-backdrop-head">
            <span>Background</span>
            <span className="sm-backdrop-name">{showBackgrounds ? previewName : "None available"}</span>
          </div>
          {showBackgrounds && (
            <div className="sm-bg-grid" role="radiogroup" aria-label="Background">
              <label key="none" className="sm-bg-tile">
                <input
                  type="radio"
                  name="Background"
                  aria-label="None"
                  value="none"
                  checked={m.background === null}
                  onClick={focusRadio}
                  onChange={() => edit({ field: "background", value: null })}
                />
                <span className="sm-bg-none" aria-hidden="true" />
              </label>
              {backgrounds.map((bg) => {
                const live = bg.id.startsWith("shader:");
                const name = bg.name || bg.id;
                const label = live ? name + " (Live)" : name;
                const selected = m.background === bg.id;
                return (
                  <label key={bg.id} className="sm-bg-tile">
                    <input
                      type="radio"
                      name="Background"
                      aria-label={label}
                      value={bg.id}
                      checked={selected}
                      onClick={focusRadio}
                      onChange={() => edit({ field: "background", value: bg.id })}
                    />
                    {bg.preview ? (
                      <img src={bg.preview.src} alt="" draggable={false} />
                    ) : (
                      <span className="sm-bg-fallback">{name}</span>
                    )}
                    {live && (
                      <span className="sm-live-icon">
                        <Icon name="media.play" size={12} />
                      </span>
                    )}
                    {selected && (
                      <span className="sm-bg-check">
                        <Icon name="status.check" size={14} />
                      </span>
                    )}
                  </label>
                );
              })}
            </div>
          )}
          {materialOptions && (
            <Segments
              label="Surface blur"
              options={materialOptions}
              value={m.material ?? "none"}
              inherited={m.material === null}
              select={(value) => edit({ field: "material", value })}
            />
          )}
        </div>
      </div>
    </div>
  );
}
