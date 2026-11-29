// Where a chat runs, at the top of Session Info (Leo, 2026-11-29: "the toggle for moving chats
// from local to autocloud/forced cloud should be near the top in session info. we can either add
// some stuff to the local top bit and say you can toggle between autocloud and cloud as well
// there"). It sits on the machine row: Local, AutoCloud or Cloud. It only draws and reports; the
// move itself is the per-chat toggle's path (hybridModel `setPin`, the chat-toggle lanes), and
// Rust decides what the move does.
import { useT } from "../i18n";
import { Menu, MenuButton, MenuPopup, MenuRadioGroup, MenuRadioItem } from "../../../ui/Menu";
import { CloudTriToggle } from "./CloudTriToggle";
import type { HybridLook, HybridPin } from "./hybridModel";
import "./cloudToggle.css";
import "./localShareSlider.css";

/// `menu`: the machine row's end word names the place and opens a menu of the three.
/// `segments`: a Local | AutoCloud | Cloud segmented control right under the machine row.
/// `glyphs`: the composer's tri-state glyphs at the machine row's end.
export type SessionInfoPlaceLook = "menu" | "segments" | "glyphs";

export type SessionInfoPlaceControl = {
  pin: HybridPin;
  onChange(pin: HybridPin): void;
  /// Without a plan the choice is drawn and any pick goes here instead (the plan's setup).
  locked?: { onClick(): void };
};

const PLACES = ["local", "auto", "cloud"] as const;
export const PLACE_KEYS = {
  local: "hybrid.place.local",
  auto: "hybrid.place.auto",
  cloud: "hybrid.place.cloud",
} as const;
const PLACE_HINT_KEYS = {
  local: "hybrid.pin.local.hint",
  auto: "hybrid.pin.auto.hint",
  cloud: "hybrid.pin.cloud.hint",
} as const;

function pick(control: SessionInfoPlaceControl, pin: HybridPin) {
  if (control.locked) control.locked.onClick();
  else if (pin !== control.pin) control.onChange(pin);
}

/// The machine row's end (`menu`, `glyphs`): stands where the kind word was.
export function SessionInfoPlaceEnd({
  control,
  look,
  toggleLook = "rainbow",
}: {
  control: SessionInfoPlaceControl;
  look: Exclude<SessionInfoPlaceLook, "segments">;
  toggleLook?: HybridLook;
}) {
  const t = useT();
  if (look === "glyphs") {
    return (
      <span className="acpmux-session-info-row__end" data-testid="session-info-place">
        <CloudTriToggle
          pin={control.pin}
          look={toggleLook}
          form="segments"
          named={false}
          onChange={(pin) => pick(control, pin)}
        />
      </span>
    );
  }
  return (
    <Menu>
      <MenuButton
        className="acpmux-session-info-link acpmux-session-info-row__end acpmux-place-row__end"
        data-menu="Place"
        data-testid="session-info-place"
      >
        {t(PLACE_KEYS[control.pin])}
        <span className="acpmux-place-row__chevron" aria-hidden="true">
          ⌄
        </span>
      </MenuButton>
      <MenuPopup
        align="end"
        label={t("hybrid.place")}
        className="acpmux-menu acpmux-picker-menu acpmux-hybrid-pin-menu"
      >
        <MenuRadioGroup value={control.pin} onValueChange={(next) => pick(control, next as HybridPin)}>
          {PLACES.map((pin) => (
            <MenuRadioItem key={pin} value={pin} closeOnClick>
              <span className="ui-menu-text">
                <span className="ui-menu-label">{t(PLACE_KEYS[pin])}</span>
                <span className="ui-menu-subtitle" data-popup-detail="">
                  {t(PLACE_HINT_KEYS[pin])}
                </span>
              </span>
            </MenuRadioItem>
          ))}
        </MenuRadioGroup>
      </MenuPopup>
    </Menu>
  );
}

/// The row under the machine row (`segments`).
export function SessionInfoPlaceSegments({ control }: { control: SessionInfoPlaceControl }) {
  const t = useT();
  return (
    <li>
      <div
        className="acpmux-place-segments"
        role="radiogroup"
        aria-label={t("hybrid.place")}
        data-testid="session-info-place"
      >
        {PLACES.map((pin) => (
          <button
            key={pin}
            type="button"
            role="radio"
            aria-checked={control.pin === pin}
            className="acpmux-place-segments__item"
            onClick={() => pick(control, pin)}
          >
            {t(PLACE_KEYS[pin])}
          </button>
        ))}
      </div>
    </li>
  );
}
