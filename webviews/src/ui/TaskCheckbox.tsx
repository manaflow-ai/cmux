import { Checkbox } from "@base-ui/react/checkbox";
import "../markdown-task-checkbox.css";
import { cx } from "./cx";

export interface TaskCheckboxProps {
  checked: boolean;
  className?: string;
}

/** The check every task box draws (markdown-task-checkbox.css sizes and colors it). */
const CHECK = (
  <svg className="cv-checkbox__check" viewBox="0 0 14 14" aria-hidden="true" focusable="false">
    <path d="M3 7.2 5.7 10 11 4.3" />
  </svg>
);

/** Read-only task-list checkbox shared by agent replies and the markdown editor. */
export function TaskCheckbox({ checked, className }: TaskCheckboxProps) {
  return (
    <Checkbox.Root
      checked={checked}
      readOnly
      className={cx(className, checked && "is-checked", "cmux-markdown-checkbox")}
    >
      {checked ? CHECK : null}
    </Checkbox.Root>
  );
}

/** The same box as a plain mark, for previews that keep the task state in their item
 * (`li[data-task]`) and hide the box from assistive technology: the diff viewer's markdown
 * preview and GitHub bodies. */
export function TaskCheckMark({ checked, className }: TaskCheckboxProps) {
  return (
    <span className={cx(className, checked && "is-checked", "cmux-markdown-checkbox")} aria-hidden="true">
      {checked ? CHECK : null}
    </span>
  );
}
