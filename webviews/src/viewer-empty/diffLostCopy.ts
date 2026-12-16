// The words of a diff tab that lost what it showed (DiffEmptyState.tsx draws them), in a plain module so the
// component file exports only components and keeps Fast Refresh.
import type { Strings } from "../pages/shared/i18n";
import { baseName, tildePath, type DiffLostTab } from "./ops";
import { E } from "./strings";

/** The title and the one line of a tab that lost what it showed; null for a plain empty tab. */
export function lostCopy(lost: DiffLostTab | null | undefined, strings: Strings, home: string | null) {
  if (!lost) return null;
  const { t, format } = strings;
  const where = lost.path ? tildePath(lost.path, home) : "";
  switch (lost.kind) {
    case "missing":
      return {
        title: t(E.lostMissingTitle),
        detail: where ? format(E.lostMissingDetail, where) : t(E.lostUnknownDetail),
      };
    case "machine":
      return {
        title: t(E.lostMachineTitle),
        detail: format(E.lostMachineDetail, lost.machine ?? "", lost.path ? baseName(lost.path) : ""),
      };
    case "chatPatch":
      return { title: t(E.lostChatTitle), detail: t(E.lostChatDetail) };
    default:
      return { title: t(E.diffTitle), detail: t(E.lostUnknownDetail) };
  }
}
