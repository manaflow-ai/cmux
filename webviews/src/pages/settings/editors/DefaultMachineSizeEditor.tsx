import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useStore } from "../context";
import type { CloudPlanLimits } from "../ops";
import { Select } from "./Select";
import { DEFAULT_MACHINE_SIZE_AUTO, DEFAULT_MACHINE_SIZE_KEY, defaultMachineSizeOptions } from "./defaultMachineSize";
import type { EditorProps } from "./types";

export { DEFAULT_MACHINE_SIZE_KEY };

/**
 * `cloud.defaultMachineSize`: a plan-aware menu of Cloud machine sizes for new Cloud machines and
 * pre-warmed spares. Sizes above the account's current plan (Plus / Pro / Max) are disabled and
 * labelled with the required plan. Selecting Automatic resets the key.
 */
export function DefaultMachineSizeEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const [plan, setPlan] = useState<CloudPlanLimits | null>(null);
  useEffect(() => {
    let live = true;
    const doc = typeof document === "undefined" ? undefined : document;
    const read = () => {
      void store
        .cloudPlan()
        .then((next) => {
          if (live && next) setPlan(next);
        })
        .catch(() => undefined);
    };
    let attached = false;
    const attach = () => {
      if (attached) return;
      window.addEventListener("focus", read);
      attached = true;
    };
    const detach = () => {
      if (!attached) return;
      window.removeEventListener("focus", read);
      attached = false;
    };
    if (!isPageHidden(doc)) {
      read();
      attach();
    }
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detach();
      } else {
        attach();
        read();
      }
    }, doc);
    return () => {
      live = false;
      stopVisibility();
      detach();
    };
  }, [store]);

  const { selected, options, selectedLockedPlan, cloudLocked } = defaultMachineSizeOptions(value, plan);
  // No Cloud plan: Cloud itself is locked (every size needs at least cmux NEXT Plus); else the picked size's plan.
  const lockNote = cloudLocked ? "Cloud needs cmux NEXT Plus" : selectedLockedPlan && `Requires ${selectedLockedPlan}`;
  return (
    <span className="inline-flex items-center gap-2">
      {lockNote && (
        <span
          className="inline-flex items-center gap-1 text-detail text-dim"
          data-default-machine-size-locked={cloudLocked ? "Plus" : selectedLockedPlan}
        >
          <PlanLockIcon />
          {lockNote}
        </span>
      )}
      <Select
        value={selected}
        disabled={disabled}
        labelId={labelId}
        onChange={(next) =>
          void (next === DEFAULT_MACHINE_SIZE_AUTO ? store.reset(row.key) : store.set(row.key, next)).catch(
            () => undefined,
          )
        }
      >
        {options.map((option) => (
          <option
            key={option.value}
            value={option.value}
            disabled={option.locked}
            data-default-machine-size={option.value}
          >
            {option.label}
          </option>
        ))}
      </Select>
    </span>
  );
}

/** The plan lock, drawn as the agent pane's (acpmux GitHubIcons LockIcon). */
function PlanLockIcon() {
  return (
    <svg
      width={12}
      height={12}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.5}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <rect x="3.5" y="7" width="9" height="6.5" rx="1.5" />
      <path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2" />
    </svg>
  );
}
