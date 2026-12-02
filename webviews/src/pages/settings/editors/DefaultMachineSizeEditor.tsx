import { useEffect, useState } from "react";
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
    const read = () => {
      void store
        .cloudPlan()
        .then((next) => {
          if (live && next) setPlan(next);
        })
        .catch(() => undefined);
    };
    read();
    window.addEventListener("focus", read);
    return () => {
      live = false;
      window.removeEventListener("focus", read);
    };
  }, [store]);

  const { selected, options, selectedLockedPlan } = defaultMachineSizeOptions(value, plan);
  return (
    <span className="inline-flex items-center gap-2">
      {selectedLockedPlan && (
        <span className="text-detail text-dim" data-default-machine-size-locked={selectedLockedPlan}>
          Requires {selectedLockedPlan}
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
