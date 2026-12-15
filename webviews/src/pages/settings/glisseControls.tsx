// Glisse controls: with Glass Controls (`appearance.glassControls`) on, the Settings page's switches
// and sliders are Glisse's Liquid Glass Switch and Slider. Glisse is MIT, by Kelvin Zhang
// (https://github.com/0kzh/glisse), vendored in src/vendor/glisse (see its README and LICENSE).
import { useSyncExternalStore } from "react";
import { Slider as GlisseSlider } from "../../vendor/glisse/slider";
import { Switch as GlisseSwitch } from "../../vendor/glisse/switch";
import { insertStyles } from "../../vendor/glisse/internal/styles";
import glisseCss from "../../vendor/glisse/styles.css?inline";
import { useStore } from "./context";
import { glassControlsOn } from "./glassControls";

export { GlisseSlider, GlisseSwitch };

let styled = false;
function ensureStyles() {
  if (styled) return;
  styled = true;
  insertStyles(glisseCss);
}

/** Whether this page draws Glisse controls; re-renders only when that answer changes. */
export function useGlisseControls(): boolean {
  const store = useStore();
  const read = () => glassControlsOn(store.getSnapshot());
  const on = useSyncExternalStore(store.subscribe, read, read);
  if (on) ensureStyles();
  return on;
}
