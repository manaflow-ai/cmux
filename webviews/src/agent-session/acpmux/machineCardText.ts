import { intl } from "../../ui/intl";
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
  intl
    .NumberFormat(globalThis.document?.documentElement?.lang || undefined, { maximumFractionDigits: 1 })
    .format(value);

/// "4 vCPU · 16 GB · 64 GB disk", or as much of it as the record says.
export function machineSpecsText(specs: MachineCardModel["specs"], t: Translate): string | undefined {
  if (!specs) return undefined;
  let out = "";
  if (specs.cpu !== undefined) out = t("machineCard.specCpu", { n: formatNumber(specs.cpu) });
  if (specs.memoryGB !== undefined) {
    const part = t("machineCard.specMemory", { n: formatNumber(specs.memoryGB) });
    out = out ? `${out} · ${part}` : part;
  }
  if (specs.diskGB !== undefined) {
    const part = t("machineCard.specDisk", { n: formatNumber(specs.diskGB) });
    out = out ? `${out} · ${part}` : part;
  }
  return out || undefined;
}

const RAW_MACHINE_HEX_RE = /^(?:[a-z]+[-_])?[0-9a-f]{12,}$/i;
const RAW_MACHINE_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/// Whether `name` is a machine's raw id, never a name for a person: `chat-9e1847ba4db343bc`, `vm_c813daded688a74e806f`,
/// a UUID, or a long run of hex. Leo's Session Info read "chat-9e1847ba4db343bc … Cloud" (2026-12-01).
export function isRawMachineId(name: string): boolean {
  const value = name.trim();
  if (value.length < 12) return false;
  return RAW_MACHINE_HEX_RE.test(value) || RAW_MACHINE_UUID_RE.test(value);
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
  return cpu ? `${t("place.cloud")} · ${t("machineCard.specCpu", { n: formatNumber(cpu) })}` : t("place.cloud");
}
