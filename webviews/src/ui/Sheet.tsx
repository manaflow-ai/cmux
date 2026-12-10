import type { KeyboardEvent, ReactNode } from "react";
import { Dialog, type DialogProps } from "./Dialog";
import { cx } from "./cx";

/** A modal sheet built on the shared dialog primitive. */
export interface SheetProps {
  open: boolean;
  onOpenChange(open: boolean): void;
  label: string;
  side?: "top" | "bottom" | "leading" | "trailing";
  className?: string;
  backdropClassName?: string;
  initialFocus?: DialogProps["initialFocus"];
  onKeyDown?: (event: KeyboardEvent<HTMLElement>) => void;
  children: ReactNode;
}

/** A dialog surface with a sheet-specific placement class and the same focus and Escape rules. */
export function Sheet({
  open,
  onOpenChange,
  label,
  side = "bottom",
  className,
  backdropClassName,
  initialFocus,
  onKeyDown,
  children,
}: SheetProps) {
  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      label={label}
      className={cx("ui-sheet", `ui-sheet-${side}`, className)}
      backdropClassName={cx("ui-sheet-backdrop", backdropClassName)}
      initialFocus={initialFocus}
      onKeyDown={onKeyDown}
    >
      {children}
    </Dialog>
  );
}
