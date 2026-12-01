import type { ReactNode } from "react";

export default function ElectronManagedAuthShell({
  children,
}: {
  readonly publishableKey: string;
  readonly children: ReactNode;
}) {
  return children;
}
