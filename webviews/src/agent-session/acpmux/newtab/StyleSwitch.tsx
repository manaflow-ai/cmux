// The New Tab page's style switch (Leo 2026-10-14, after cx-txe89): one small round dot per page
// style under the page, the current one in the accent (a dot that slides to a new pick) and the rest
// dim. A pointer over a dot shows its name over it; a pick shows the picked name for a moment, then
// fades it. Keyboard focus keeps the name visible until blur. Native radios carry the names and fill each dot's
// hit target, larger than the dot. The row never changes size or place, so nothing shifts. The
// accent dot is the shared sliding indicator (ui/motion,
// useSlidingIndicator): placed with no motion in its first frame, it slides on transform over the
// scale's standard step (180 ms) on a pick, from where it is drawn if a pick interrupts a slide, and
// is placed at once with Reduce Motion, motion off or a hidden page.
import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { ChoiceGroup } from "../../../ui/ChoiceGroup";
import { type IndicatorTravel, useSlidingIndicator } from "../../../ui/motion/SlidingIndicator";
import { FOCUS_LOCATION_EVENT } from "../newTabModel";
import { useNt } from "./strings";
import { PAGE_STYLES, type PageStyle } from "./templates";
import { focusRingShown } from "../../../ui/focusModality";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// How long a pick's name stays before it fades.
const PICKED_NAME_MS = 1100;

export function StyleSwitch({
  current,
  onPick,
  onCancel,
}: {
  current: PageStyle;
  onPick(style: PageStyle): void;
  onCancel(): void;
}) {
  const nt = useNt();
  return (
    <DotSwitch
      options={PAGE_STYLES}
      current={current}
      label={nt("templates")}
      name={(style) => nt(`template.${style}`)}
      radioName="nt-style"
      onPick={onPick}
      onCancel={onCancel}
      onPointerPick={(view) => view.dispatchEvent(new view.Event(FOCUS_LOCATION_EVENT))}
    />
  );
}

/// The dots for picking among page styles.
export function DotSwitch<Option extends string>({
  options,
  current,
  label: groupLabel,
  name,
  radioName,
  className = "nt-style",
  onPick,
  onCancel,
  onPointerPick,
  travel = "ease",
}: {
  options: readonly Option[];
  current: Option;
  /// The group's accessible name.
  label: string;
  /// A dot's name: over it while pointed at, and its radio's.
  name(option: Option): string;
  /// The radios' group name; unset, one of the switch's own.
  radioName?: string;
  className?: string;
  onPick(option: Option): void;
  /// Escape or Return in the group.
  onCancel(): void;
  /// After a pick by the pointer, in the dots' window: back to the field (unset, as onCancel).
  onPointerPick?(view: Window & typeof globalThis): void;
  /// How the accent dot travels to a pick: the scale's ease-out over 180 ms (the spec), the spring,
  /// or not at all (gallery variants).
  travel?: IndicatorTravel;
}) {
  const ownName = useId();
  const group = useRef<HTMLDivElement>(null);
  const mark = useRef<HTMLSpanElement>(null);
  const label = useRef<HTMLSpanElement>(null);
  // A pointer pressed a dot and no key has gone down since: the next pick is the pointer's.
  const pressed = useRef(false);
  const pickFrame = useRef<{ view: Window; id: number } | null>(null);
  const stopPickVisibility = useRef<(() => void) | null>(null);
  const cancelPickFrame = () => {
    if (pickFrame.current) {
      pickFrame.current.view.cancelAnimationFrame(pickFrame.current.id);
      pickFrame.current = null;
    }
    stopPickVisibility.current?.();
    stopPickVisibility.current = null;
  };
  useEffect(() => cancelPickFrame, []);
  // The dot whose name shows: pointer hover, keyboard focus, then a recent pick.
  const [hovered, setHovered] = useState<Option | undefined>();
  const [picked, setPicked] = useState<Option | undefined>();
  const [focused, setFocused] = useState<Option | undefined>();
  const named = hovered ?? focused ?? picked;
  // The last name shown stays in place while it fades.
  const [shown, setShown] = useState<Option | undefined>();
  if (named && named !== shown) setShown(named);

  useEffect(() => {
    if (!picked) return;
    const doc = group.current?.ownerDocument;
    const dueAt = Date.now() + PICKED_NAME_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let stopVis = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const finish = () => {
      if (done) return;
      done = true;
      clear();
      stopVis();
      setPicked(undefined);
    };
    const arm = () => {
      if (done || timer !== undefined || isPageHidden(doc)) return;
      const left = dueAt - Date.now();
      if (left <= 0) {
        finish();
        return;
      }
      timer = setTimeout(() => {
        timer = undefined;
        finish();
      }, left);
    };
    stopVis = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) clear();
      else arm();
    }, doc);
    arm();
    return () => {
      done = true;
      clear();
      stopVis();
    };
  }, [picked]);

  // The accent dot sits on the current dot (its label carries data-selected) and slides to a pick.
  useSlidingIndicator(mark, { selected: current, travel });

  useLayoutEffect(() => {
    const root = group.current;
    if (!shown || !root) return;
    const doc = root.ownerDocument;
    const place = () => {
      if (isPageHidden(doc)) return;
      const option = group.current?.querySelector<HTMLElement>(`[data-style="${shown}"]`);
      if (option && label.current) label.current.style.left = `${option.offsetLeft + option.offsetWidth / 2}px`;
    };
    if (!isPageHidden(doc)) {
      place();
      return;
    }
    let done = false;
    let stop = () => {};
    const replay = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      place();
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) replay();
    }, doc);
    if (!isPageHidden(doc)) replay();
    return () => {
      done = true;
      stop();
    };
  }, [shown]);

  return (
    <ChoiceGroup label={groupLabel} className={className} onSubmit={onCancel} onCancel={onCancel}>
      <div
        ref={group}
        className="nt-style-options"
        onPointerOut={(event) => {
          if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setHovered(undefined);
        }}
      >
        <span ref={label} className="nt-style-name" aria-hidden="true" data-shown={named ? "" : undefined}>
          {shown ? name(shown) : ""}
        </span>
        <span ref={mark} className="nt-style-mark" aria-hidden="true" />
        {options.map((style) => (
          <label
            key={style}
            className="nt-style-option"
            data-style={style}
            data-selected={style === current ? "" : undefined}
            onPointerOver={() => setHovered(style)}
            onPointerDown={() => {
              pressed.current = true;
              setFocused(undefined);
            }}
          >
            <input
              className="nt-style-input"
              type="radio"
              name={radioName ?? ownName}
              value={style}
              aria-label={name(style)}
              checked={style === current}
              onFocus={(event) => {
                if (focusRingShown(event.currentTarget)) {
                  setFocused(style);
                  setHovered(undefined);
                }
              }}
              onBlur={() => setFocused(undefined)}
              onKeyDown={() => {
                pressed.current = false;
                setFocused(style);
                setHovered(undefined);
              }}
              onChange={(event) => {
                // From the events, never a clock: a pointer's pick follows its press on a dot (a key
                // since clears it) or is a click that counts its presses (detail 1 or more); the
                // arrow keys' pick is a click of detail 0, or a plain change event. (By type, not
                // instanceof: the dots may sit in another window than this code's.)
                const native = event.nativeEvent;
                const clicked = native.type === "click" && (native as MouseEvent).detail > 0;
                const fromKeys = !pressed.current && !clicked;
                pressed.current = false;
                const input = event.currentTarget;
                onPick(style);
                // Keyboard feedback belongs to focus; only a pointer pick gets timed feedback.
                // Otherwise Tab away can reveal a stale pick after onBlur clears focused.
                setPicked(fromKeys ? undefined : style);
                // Picked by keys, the new dot's name shows, not the one a resting pointer is over.
                if (fromKeys) setHovered(undefined);
                // After the pick's commit, where a page that mounts for it (Classic, or a screen
                // from Classic) has focused its field: arrow keys keep moving through the styles; a
                // click goes back to the field.
                const doc = input.ownerDocument;
                const view = doc.defaultView;
                cancelPickFrame();
                if (view) {
                  const runPick = () => (fromKeys ? input.focus() : onPointerPick ? onPointerPick(view) : onCancel());
                  const arm = () => {
                    if (isPageHidden(doc) || pickFrame.current) return;
                    const id = view.requestAnimationFrame(() => {
                      pickFrame.current = null;
                      if (isPageHidden(doc)) return;
                      stopPickVisibility.current?.();
                      stopPickVisibility.current = null;
                      runPick();
                    });
                    pickFrame.current = { view, id };
                  };
                  if (typeof doc.addEventListener === "function") {
                    stopPickVisibility.current = onPageVisibilityChange((hidden) => {
                      if (hidden) {
                        if (pickFrame.current) {
                          pickFrame.current.view.cancelAnimationFrame(pickFrame.current.id);
                          pickFrame.current = null;
                        }
                      } else {
                        arm();
                      }
                    }, doc);
                  }
                  arm();
                }
              }}
            />
          </label>
        ))}
      </div>
    </ChoiceGroup>
  );
}
