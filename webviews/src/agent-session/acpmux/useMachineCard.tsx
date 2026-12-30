import { useMemo } from "react";
import { useT } from "./i18n";
import { peerCloudMachine } from "./peerCloudMachine";
import { cloudMachinesHost, runCloudMachine, useCloudMachines, type CloudMachine } from "./cloudMachines";
import type { MachineResources } from "./machineResources";
import { machineCard, machineCardDot, type MachineCardModel, type PickerCard } from "./machineCardModel";
import { MachineCard, WakeIcon } from "./MachineCard";
import { isRawMachineId, machineDisplayName, machineStatusWord } from "./machineCardText";

/// The chip's machine, as ComposerContext knows it (its `Computer` row).
export type MachineCardComputer = {
  id: string;
  label: string;
  kind: string;
  connected?: boolean;
  resources?: MachineResources;
  cloudMachine?: CloudMachine;
  /// The machine never has a usage reading (a Cloud v2 machine is no acpmux peer): the card says its size and
  /// state and never "No usage reading from this machine yet".
  noReadings?: boolean;
};

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;
type MachineCardResult = {
  card?: PickerCard;
  dot?: { live: boolean; sleep?: "paused" | "resuming"; words: string };
  model?: MachineCardModel;
  wake?: () => void;
};
const EMPTY_MACHINE_CARD_RESULT: MachineCardResult = {};
const EMPTY_WAKE_ACTIONS: NonNullable<PickerCard["actions"]> = [];

/// The card and chip dot for a started chat on a Cloud machine (`computer`), nothing for any other
/// chat. The account's record of the machine is its own row's, else the one named as the chat's
/// peer (peerCloudMachine: one machine of that name, never a guess between two). Wake machine runs
/// the app's Resume for that machine (`cloudMachine.resume`, the `cloudResumeMachine` action, on the
/// row's own click), and the list shows it waking at once (runCloudMachine). `model` and `wake` are the same card as
/// data, for a surface that draws its own rows (Session Info's native panel).
export function useMachineCard(
  computer: MachineCardComputer | undefined,
  enabled: boolean,
  call: Call = cloudMachinesHost,
): MachineCardResult {
  const t = useT();
  const machines = useCloudMachines();
  const cloud = enabled && computer?.kind === "cloud" ? computer : undefined;
  const machine = cloud
    ? (cloud.cloudMachine ?? peerCloudMachine(machines, cloud.id) ?? peerCloudMachine(machines, cloud.label))
    : undefined;
  const model = useMemo(() => {
    if (!cloud) return undefined;
    const input: Parameters<typeof machineCard>[0] = { name: cloud.label };
    if (machine) input.machine = machine;
    if (cloud.connected !== undefined) input.connected = cloud.connected;
    if (cloud.resources) input.resources = cloud.resources;
    const card = machineCard(input);
    return cloud.noReadings && card.usage.kind === "unread" ? { ...card, usage: { kind: "asleep" as const } } : card;
  }, [cloud, machine]);
  if (!model) return EMPTY_MACHINE_CARD_RESULT;
  const dot = machineCardDot(model.status);
  const wake =
    machine && model.status === "paused"
      ? [
          {
            id: "wake",
            text: t("machineCard.wake"),
            icon: <WakeIcon />,
            run: () => void runCloudMachine(machine, call),
          },
        ]
      : EMPTY_WAKE_ACTIONS;
  const result: MachineCardResult = {
    card: { header: <MachineCard model={model} />, actions: wake, continueOn: t("machineCard.continueOn") },
    model,
  };
  if (wake[0]) result.wake = wake[0].run;
  if (dot && model.status) result.dot = { ...dot, words: machineStatusWord(model.status, t) };
  return result;
}

/// The name a machine shows (machineCardText.ts `machineDisplayName`): a Cloud machine whose name is a raw id reads as
/// the account record's name or its size. `raw` keeps the id for lookups and the tooltip. The composer's machine chip and
/// Session Info's machine row read it, so both say the same name.
export function useMachineName(
  kind: string,
  raw: string | undefined,
): { name: string | undefined; raw: string | undefined } {
  const t = useT();
  const machines = useCloudMachines();
  if (kind !== "cloud" || !raw || !isRawMachineId(raw)) return { name: raw, raw };
  const record = peerCloudMachine(machines, raw) ?? machines.find((machine) => machine.id === raw);
  return { name: machineDisplayName(raw, record, t), raw };
}
