import { useEffect, useRef } from "react";

/** Frame-stepping keys (Left/Right/Home/End) when plain and not composing. */
export function frameKeyStep(
  event: Pick<KeyboardEvent, "key" | "metaKey" | "ctrlKey" | "altKey"> & {
    shiftKey?: boolean;
    defaultPrevented?: boolean;
    isComposing?: boolean;
    keyCode?: number;
  },
) {
  if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return undefined;
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return undefined;
  if (event.key === "ArrowLeft") return -1;
  if (event.key === "ArrowRight") return 1;
  if (event.key === "Home") return -Infinity;
  if (event.key === "End") return Infinity;
  return undefined;
}

/** A key typed into a field, or one a control uses to move inside itself, is not a frame step. */
function ownsArrows(target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  if (target instanceof HTMLElement && target.isContentEditable) return true;
  return (
    target.closest("input, textarea, select, [role=toolbar], [role=radiogroup], [role=listbox], [role=menu]") !== null
  );
}

/** Left / Right (Home / End) step the shown frames wherever focus is not in a field or a control that
 * moves with the arrows: in the split layout and in the dialog over the timeline or grid alike (only
 * one viewer is ever shown). F turns Full Screen on or off and Escape leaves it. A chord stays the
 * host's. */
export function useFrameKeys(
  step: (delta: number) => void,
  full: boolean,
  setFull: ((on: boolean) => void) | undefined,
) {
  const latest = useRef({ step, full, setFull });
  latest.current = { step, full, setFull };
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229 || ownsArrows(event.target)) return;
      const chord = event.metaKey || event.ctrlKey || event.altKey;
      const { setFull } = latest.current;
      if (!chord && setFull && (event.key === "f" || event.key === "F")) {
        event.preventDefault();
        setFull(!latest.current.full);
        return;
      }
      if (!chord && !event.shiftKey && event.key === "Escape" && latest.current.full) {
        event.preventDefault();
        setFull?.(false);
        return;
      }
      const delta = frameKeyStep(event);
      if (delta === undefined) return;
      event.preventDefault();
      latest.current.step(delta);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
}
