import type { Translate } from "./i18n";
import type { CloudMachine } from "./cloudMachines";
import type { MachineCardModel, MachineCardStatus } from "./machineCardModel";
import { MACHINE_WORD_KEYS } from "./machineStateWords";

/// The status's word: Awake and Asleep, as the person says it of a machine. The keys are the chip's
/// too (machineStateWords.ts, Rust's `power::Word`).
export function machineStatusWord(status: MachineCardStatus, t: Translate): string {
  switch (status) {
    case "awake":
      return t(MACHINE_WORD_KEYS.awake);
    case "paused":
      return t(MACHINE_WORD_KEYS.asleep);
    case "starting":
      return t(MACHINE_WORD_KEYS.waking);
    case "failed":
      return t(MACHINE_WORD_KEYS.failed);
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
/// a UUID, or a long run of hex. Leo's Session Info read "chat-9e1847ba4db343bc … Cloud" (2026-12-01).
export function isRawMachineId(name: string): boolean {
  const value = name.trim();
  return (
    /^(?:[a-z]+[-_])?[0-9a-f]{12,}$/i.test(value) ||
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
