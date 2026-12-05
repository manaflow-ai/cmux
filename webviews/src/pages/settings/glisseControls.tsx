// The Settings page's controls are Glisse's: Kelvin Zhang's Liquid Glass components for the web
// (https://github.com/0kzh/glisse, MIT), vendored as source in src/vendor/glisse (its README names
// the upstream commit and any local change; LICENSE travels with it; THIRD_PARTY_LICENSES.md lists
// it). Switches, sliders and segmented controls are Glisse's own components; pop-up buttons and
// their menus wear Glisse's glass (glisse.css) over the shared Menu, so a menu still appears at
// once and fades only as it goes (the menu rule). The cmux colors come in through glisse.css.
import type { ReactNode } from "react";
import { insertStyles } from "../../vendor/glisse/internal/styles";
import { SegmentedControl } from "../../vendor/glisse/segmented-control";
import { Slider as GlisseSlider } from "../../vendor/glisse/slider";
import glisseCss from "../../vendor/glisse/styles.css?inline";
import { Switch as GlisseSwitch } from "../../vendor/glisse/switch";

export { GlisseSlider, GlisseSwitch };

// Glisse's sheet goes first in <head> (insertStyles prepends), so the page's own CSS, glisse.css
// included, wins every tie. Once per document, before the first control draws.
insertStyles(glisseCss);

/** One segment: its value, its label, and the name VoiceOver reads when the label is short. */
export interface SegmentChoice {
  value: string;
  label: ReactNode;
  name?: string;
}

/**
 * A row of a few choices as Glisse's segmented control (a thumb on a track that lifts into a lens
 * while held or dragged). `disabled` disables every segment through the fieldset around it, which
 * a button honors natively; `name` labels the group.
 */
export function GlisseSegmented({
  choices,
  value,
  onChange,
  disabled = false,
  name,
  labelledBy,
  className,
}: {
  choices: readonly SegmentChoice[];
  value: string | null;
  onChange(value: string): void;
  disabled?: boolean;
  name?: string;
  labelledBy?: string;
  className?: string;
}) {
  return (
    <fieldset className={className ? `glisse-segmented ${className}` : "glisse-segmented"} disabled={disabled}>
      <SegmentedControl
        size="sm"
        aria-label={labelledBy ? undefined : name}
        aria-labelledby={labelledBy}
        items={choices.map((choice) => ({
          value: choice.value,
          // A short label (Density's "S") carries its full name for VoiceOver.
          label: choice.name ? (
            <>
              <span aria-hidden="true">{choice.label}</span>
              <span className="glisse-sr">{choice.name}</span>
            </>
          ) : (
            choice.label
          ),
        }))}
        value={value}
        onValueChange={(next) => {
          if (next !== value) onChange(next);
        }}
      />
    </fieldset>
  );
}
