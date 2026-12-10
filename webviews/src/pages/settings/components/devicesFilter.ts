import { deviceKindOf, type DeviceKind } from "../../../ui/deviceKinds";
import type { CloudMachine } from "../../cloud/ops";
import type { DevicesDevice } from "../ops";

/** Exact cmux-platform ephemeral lease VM name format (`lease-lease_<base36>_<8hex>`, Scaler.ts). */
const LEGACY_CLOUD_LEASE_NAME = /^lease-lease_[0-9a-z]+_[0-9a-f]{8}$/i;

const NON_LINUX_PERSONAL_KINDS = new Set<DeviceKind>([
  "macbook",
  "mac-mini",
  "imac",
  "mac-studio",
  "mac-pro",
  "iphone",
  "ipad",
]);

function normalizeDeviceKey(value: string | null | undefined): string {
  return (value ?? "").trim().toLowerCase();
}

function isLinuxDevice(device: Pick<DevicesDevice, "platform" | "platformKey" | "kind">): boolean {
  if (device.platformKey) return device.platformKey === "linux";
  const resolvedKind = deviceKindOf(device.kind);
  if (resolvedKind && NON_LINUX_PERSONAL_KINDS.has(resolvedKind)) return false;
  if (resolvedKind === "linux-desktop" || resolvedKind === "linux-server") return true;
  return normalizeDeviceKey(device.platform) === "linux";
}

/**
 * Whether a device-hub row belongs to a managed cmux Cloud VM and should be excluded from
 * Settings > Devices > Other Devices.
 *
 * Uses structured metadata first:
 * 1. `kind === "cloud"` from the device hub / host registration.
 * 2. Authoritative `cmux.cloud.machine.list` entries matched against Linux hub records (catches
 *    already-registered Cloud VMs like `auto-demo` or `cloud-chats-7` whose hub row predates `kind: "cloud"`).
 * 3. Legacy ephemeral cmux-platform lease VMs (`lease-lease_<seq>_<8hex>`) on Linux, which may
 *    already be deleted and absent from `cloud.machine.list`.
 *
 * Personal Macs, iPhones/iPads, Windows PCs, and user-owned Linux/Tailscale hosts are preserved.
 */
export function isCloudOtherDevice(
  device: Pick<DevicesDevice, "id" | "name" | "platform" | "platformKey" | "kind">,
  cloudMachines?: readonly Pick<CloudMachine, "id" | "name">[] | null,
): boolean {
  if (deviceKindOf(device.kind) === "cloud") return true;
  if (!isLinuxDevice(device)) return false;
  if (LEGACY_CLOUD_LEASE_NAME.test(device.name.trim())) return true;
  if (!cloudMachines || cloudMachines.length === 0) return false;
  const deviceName = normalizeDeviceKey(device.name);
  const deviceId = normalizeDeviceKey(device.id);
  for (const machine of cloudMachines) {
    const machineName = normalizeDeviceKey(machine.name);
    const machineId = normalizeDeviceKey(machine.id);
    if (
      (deviceName && (deviceName === machineName || deviceName === machineId)) ||
      (deviceId && deviceId === machineId)
    ) {
      return true;
    }
  }
  return false;
}
