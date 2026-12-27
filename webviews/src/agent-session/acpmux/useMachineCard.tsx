import { useMemo } from "react";
import { useT } from "./i18n";
import { peerCloudMachine } from "./peerCloudMachine";
import {
  cloudMachinesHost,
  refreshCloudMachines,
  runCloudMachine,
  useCloudMachines,
  type CloudMachine,
} from "./cloudMachines";
import type { MachineResources } from "./machineResources";
import { machineCard, machineCardDot, type MachineCardModel, type PickerCard } from "./machineCardModel";
import { MachineCard, ReconnectIcon, WakeIcon } from "./MachineCard";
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
  onReconnect?: (peer: string) => Promise<unknown> | void,
): {
  card?: PickerCard;
  dot?: { live: boolean; sleep?: "paused" | "resuming"; words: string };
  model?: MachineCardModel;
  wake?: () => void;
  reconnect?: () => void;
} {
  const t = useT();
  const machines = useCloudMachines();
  const cloud = enabled && computer?.kind === "cloud" ? computer : undefined;
  const machine = cloud
    ? (cloud.cloudMachine ?? peerCloudMachine(machines, cloud.id) ?? peerCloudMachine(machines, cloud.label))
    : undefined;
  const model = useMemo(() => {
    if (!cloud) return undefined;
    const card = machineCard({
      name: cloud.label,
      ...(machine ? { machine } : {}),
      ...(cloud.connected !== undefined ? { connected: cloud.connected } : {}),
      ...(cloud.resources ? { resources: cloud.resources } : {}),
    });
    return cloud.noReadings && card.usage.kind === "unread" ? { ...card, usage: { kind: "asleep" as const } } : card;
  }, [cloud, machine]);
  if (!model) return {};
  const dot = machineCardDot(model.status, model.needsReconnect);
  const dotWords = model.needsReconnect
    ? t("machineLink.offline")
    : model.status
      ? machineStatusWord(model.status, t)
      : undefined;
  const wakeAction =
    machine && model.status === "paused"
      ? {
          id: "wake",
          text: t("machineCard.wake"),
          icon: <WakeIcon />,
          run: () => void runCloudMachine(machine, call),
        }
      : undefined;
  const reconnectAction =
    machine && model.needsReconnect && cloud
      ? {
          id: "reconnect",
          text: t("machineCard.reconnect"),
          icon: <ReconnectIcon />,
          run: () => {
            if (onReconnect) {
              void Promise.resolve(onReconnect(cloud.id)).catch(() => undefined);
              void refreshCloudMachines(call);
            } else {
              void runCloudMachine(machine, call);
            }
          },
        }
      : undefined;
  const actions = wakeAction ? [wakeAction] : reconnectAction ? [reconnectAction] : [];
  return {
    card: { header: <MachineCard model={model} />, actions, continueOn: t("machineCard.continueOn") },
    model,
    ...(wakeAction ? { wake: wakeAction.run } : {}),
    ...(reconnectAction ? { reconnect: reconnectAction.run } : {}),
    ...(dot && dotWords ? { dot: { ...dot, words: dotWords } } : {}),
  };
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
