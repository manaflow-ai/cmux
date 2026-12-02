import type { Translate } from "./i18n";
import type { CloudMachine } from "./cloudMachines";
import type { MachineCardModel, MachineCardStatus } from "./machineCardModel";

/// The status's word: Awake and Asleep, as the person says it of a machine.
export function machineStatusWord(status: MachineCardStatus, t: Translate): string {
  switch (status) {
    case "awake":
      return t("machineCard.awake");
    case "paused":
      return t("machineCard.asleep");
    case "starting":
      return t("machineCard.waking");
    case "failed":
      return t("machineCard.failed");
  }
}

export const formatNumber = (value: number) =>
  value.toLocaleString(globalThis.document?.documentElement?.lang || undefined, { maximumFractionDigits: 1 });

/// "4 vCPU · 16 GB · 64 GB disk", or as much of it as the record says.
export function machineSpecsText(specs: MachineCardModel["specs"], t: Translate): string | undefined {
  if (!specs) return undefined;
  const parts = [
    specs.cpu !== undefined ? t("machineCard.specCpu", { n: formatNumber(specs.cpu) }) : undefined,
    specs.memoryGB !== undefined ? t("machineCard.specMemory", { n: formatNumber(specs.memoryGB) }) : undefined,
    specs.diskGB !== undefined ? t("machineCard.specDisk", { n: formatNumber(specs.diskGB) }) : undefined,
  ].filter((part): part is string => part !== undefined);
  return parts.length > 0 ? parts.join(" · ") : undefined;
}

/// Whether `name` is a machine's raw id, never a name for a person: `chat-9e1847ba4db343bc`, `vm_c813daded688a74e806f`,
/// a UUID, a long run of hex, or the name the warm pool gives a machine it leases to a new chat
/// (`lease-lease_1jj_fd49a593`). Leo's Session Info read "chat-9e1847ba4db343bc … Cloud" (2026-12-01); Austin's chip
/// read "lease-lease_1jj_fd49a593" (2026-12-01: "it should just show local machine or just cloud").
export function isRawMachineId(name: string): boolean {
  const value = name.trim();
  return (
    /^(?:[a-z]+[-_])?[0-9a-f]{12,}$/i.test(value) ||
    /^(?:lease[-_])+[0-9a-z]+_[0-9a-f]{6,}$/i.test(value) ||
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value)
  );
}

/// What a Cloud machine is called on screen: its own name, else the account record's name for it, else "Cloud · 4 vCPU"
/// from the record's size, else "Cloud". A raw id is never shown as the name; it stays in the tooltip.
export function machineDisplayName(
  raw: string | undefined,
  record: Pick<CloudMachine, "name" | "size"> | undefined,
  t: Translate,
): string {
  if (raw && !isRawMachineId(raw)) return raw;
  if (record?.name && !isRawMachineId(record.name)) return record.name;
  const cpu = record?.size?.cpu;
  return cpu ? [t("place.cloud"), t("machineCard.specCpu", { n: formatNumber(cpu) })].join(" · ") : t("place.cloud");
}
