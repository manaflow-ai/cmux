import type { ReactNode } from "react";

export default function BrowserManagedAuthShell({
  children,
}: {
  readonly publishableKey: string;
  readonly children: ReactNode;
}) {
  return children;
}
