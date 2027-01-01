import { type ReactNode, useLayoutEffect } from "react";

/** Publish the selected variant only after its React tree has committed. */
export function VariantCommit({
  entry,
  variant,
  onCommit,
  children,
}: {
  entry: string;
  variant: string;
  onCommit: (entry: string, variant: string) => void;
  children: ReactNode;
}) {
  useLayoutEffect(() => {
    onCommit(entry, variant);
  }, [entry, variant, onCommit]);
  return children;
}
