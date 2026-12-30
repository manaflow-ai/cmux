// The desktop host advertises Cloud launch support separately from connection readiness.
import { createContext, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { cloudMachineForRegistry } from "./cloudMachines";
import { pageIsKey, watchPageKey } from "./pageKey";

export type CloudConnectionReason = "none" | "signedOut" | "off" | "cloudOff";

export type CloudServed = {
  runnableFamilies: readonly string[];
  servedHarnesses?: readonly string[];
  pendingHarnesses?: readonly string[];
  unavailableEndpointHarnesses?: readonly string[];
  families: Readonly<Partial<Record<string, boolean>>>;
  reasons?: Readonly<Partial<Record<string, CloudConnectionReason>>>;
};

/// Match the launch id using the host's CloudSetup.family(of:) rules.
export function cloudPickerFamily(served: CloudServed | undefined, harness: string): string | undefined {
  if (served?.servedHarnesses?.includes(harness) || served?.pendingHarnesses?.includes(harness)) return harness;
  if (served?.unavailableEndpointHarnesses?.includes(harness)) return undefined;
  const id = harness.toLowerCase();
  return served?.runnableFamilies.find(
    (family) => id === family || id.startsWith(family + "-") || id.startsWith(family + ":"),
  );
}

export function cloudPickerState(served: CloudServed | undefined, harness: string) {
  if (!served) return undefined;
  if (served.servedHarnesses?.includes(harness)) return "ready";
  if (served.pendingHarnesses?.includes(harness)) return "pending";
  if (served.unavailableEndpointHarnesses?.includes(harness)) return "unsupported";
  // These guest harnesses need no Cloud model connection.
  if (harness === "opencode" || harness === "pi") return "ready";
  const family = cloudPickerFamily(served, harness);
  if (!family) return "unsupported";
  const ready = served.families[family];
  return ready === undefined ? undefined : ready ? "ready" : "disconnected";
}

const CLOUD_REASON_LABELS = {
  none: "composer.envNotConnected",
  signedOut: "turn.signInAgain",
  off: "picker.cloud.connectionOff",
  cloudOff: "picker.cloud.connectionOff",
} as const satisfies Record<CloudConnectionReason, string>;

const EMPTY_CLOUD_SERVED_OPTS: {
  watchKey?: typeof watchPageKey;
  isKey?: typeof pageIsKey;
  readMachine?(): string | null | undefined;
  environment?: string;
} = {};

/// The picker's note for a locked Cloud family, drawn beside its Connect action (ModelPicker `signInActionFor`).
export function cloudPickerReason(served: CloudServed | undefined, harness: string) {
  const family = cloudPickerFamily(served, harness);
  return CLOUD_REASON_LABELS[(family && served?.reasons?.[family]) || "none"];
}

/// No readiness answer (including a host that predates runnableFamilies) leaves the local picker.
export function readCloudServed(reply: unknown): CloudServed | undefined {
  if (!reply || typeof reply !== "object") return undefined;
  const { families, runnableFamilies, reasons, servedHarnesses, pendingHarnesses, unavailableEndpointHarnesses } =
    reply as {
      families?: unknown;
      runnableFamilies?: unknown;
      servedHarnesses?: unknown;
      pendingHarnesses?: unknown;
      unavailableEndpointHarnesses?: unknown;
      reasons?: unknown;
    };
  if (!families || typeof families !== "object" || !Array.isArray(runnableFamilies)) return undefined;
  const runnable: string[] = [];
  const familyMap: Partial<Record<string, boolean>> = {};
  let decidedCount = 0;
  const reasonMap: Partial<Record<string, CloudConnectionReason>> = {};
  let reasonCount = 0;
  const hasReasons = Boolean(reasons && typeof reasons === "object");
  for (const family of runnableFamilies) {
    if (typeof family !== "string") continue;
    runnable.push(family);
    const value = Object.getOwnPropertyDescriptor(families, family)?.value;
    if (typeof value !== "boolean") continue;
    familyMap[family] = value;
    decidedCount += 1;
    if (!value && hasReasons) {
      const reason: unknown = Object.getOwnPropertyDescriptor(reasons, family)?.value;
      if (reason === "none" || reason === "signedOut" || reason === "off" || reason === "cloudOff") {
        reasonMap[family] = reason;
        reasonCount += 1;
      }
    }
  }
  const readNonEmpty = (raw: unknown): string[] => {
    const out: string[] = [];
    if (!Array.isArray(raw)) return out;
    for (const id of raw) if (typeof id === "string" && id.length > 0) out.push(id);
    return out;
  };
  const exact = readNonEmpty(servedHarnesses);
  const unavailable = readNonEmpty(unavailableEndpointHarnesses);
  const pending = readNonEmpty(pendingHarnesses);
  if (!decidedCount && !exact.length && !pending.length && !unavailable.length) return undefined;
  const result: CloudServed = { runnableFamilies: runnable, families: familyMap };
  if (exact.length) result.servedHarnesses = exact;
  if (pending.length) result.pendingHarnesses = pending;
  if (unavailable.length) result.unavailableEndpointHarnesses = unavailable;
  if (reasonCount) result.reasons = reasonMap;
  return result;
}

/** Apply the returned family only if the composer is still on the same unsent pick. */
export function selectFamilyOnReturn(
  family: string,
  readPick: () => { harness: string | undefined; revision: readonly unknown[] } | undefined,
  select: () => void,
): () => void {
  const before = readPick();
  return () => {
    const current = readPick();
    if (!before || !current || before.harness !== current.harness) return;
    if (
      current.revision.length !== before.revision.length ||
      current.revision.some((value, index) => value !== before.revision[index])
    )
      return;
    if (cloudPickerFamily({ runnableFamilies: [family], families: {} }, current.harness ?? "") !== family) select();
  };
}

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// Undefined is automatic placement. Null means the explicit peer has no verified account VM.
export function cloudPickerMachineForDraft(
  machine: string | null | undefined,
  peer: string | null | undefined,
  registries: Readonly<Partial<Record<string, string>>> | undefined,
) {
  if (peer === undefined) return machine ?? undefined;
  return (
    (peer &&
      cloudMachineForRegistry(registries && Object.hasOwn(registries, peer) ? registries[peer] : undefined)?.id) ||
    null
  );
}

type CloudReturn = {
  family: string;
  machine?: string | undefined;
  onReady(): void;
  unwatch(): void;
};

/// Read when Cloud is picked, when the picker opens, and once on return from Connect.
export function useCloudServed(
  call: Native,
  active: boolean,
  {
    watchKey = watchPageKey,
    isKey = pageIsKey,
    readMachine,
    environment,
  }: {
    watchKey?: typeof watchPageKey;
    isKey?: typeof pageIsKey;
    readMachine?(): string | null | undefined;
    environment?: string;
  } = EMPTY_CLOUD_SERVED_OPTS,
) {
  const [served, setServed] = useState<CloudServed>();
  const reads = useRef(0);
  const lastMachine = useRef<string | null | undefined>(undefined);
  const pendingReturn = useRef<CloudReturn>(undefined);
  const returned = useRef<CloudReturn>(undefined);
  const callRef = useRef(call);
  useLayoutEffect(() => {
    callRef.current = call;
  }, [call]);
  const read = useCallback(() => {
    const id = ++reads.current;
    const machine = readMachine?.();
    if (machine !== lastMachine.current) {
      lastMachine.current = machine;
      setServed(undefined);
    }
    if (machine === null) return;
    const stateParams: Record<string, unknown> = {};
    if (machine) stateParams.machine = machine;
    if (environment) stateParams.environment = environment;
    void callRef.current("cloud.setup.state", stateParams).then(
      (reply) => {
        if (id !== reads.current || readMachine?.() !== machine) return;
        const next = readCloudServed(reply);
        setServed(next);
        const wanted = returned.current;
        returned.current = undefined;
        const state = wanted && cloudPickerState(next, wanted.family);
        if (wanted && wanted.machine === machine && (state === "ready" || state === "pending")) wanted.onReady();
      },
      () => {
        if (id !== reads.current) return;
        returned.current = undefined;
        setServed(undefined);
      },
    );
  }, [environment, readMachine]);
  const disarm = useCallback(() => {
    pendingReturn.current?.unwatch();
    pendingReturn.current = undefined;
    returned.current = undefined;
  }, []);
  if (!active && served !== undefined) setServed(undefined);
  useEffect(() => {
    if (!active) return;
    read();
    return () => {
      reads.current += 1;
      disarm();
    };
  }, [active, disarm, read]);
  const refresh = useCallback(() => {
    if (active) read();
  }, [active, read]);
  const openSettings = useCallback(
    (family: string, onReady: () => void) => {
      if (!active) return;
      disarm();
      const machine = readMachine?.();
      if (machine === null) return;
      // A new Connect replaces a return read already in flight.
      reads.current += 1;
      const wanted = {
        family,
        machine,
        onReady,
        unwatch: watchKey(() => {
          if (!isKey() || pendingReturn.current !== wanted) return;
          disarm();
          returned.current = wanted;
          read();
        }),
      };
      pendingReturn.current = wanted;
      const connectParams: Record<string, unknown> = { family };
      if (machine) connectParams.machine = machine;
      if (environment) connectParams.environment = environment;
      void callRef.current("cloud.connect", connectParams).catch(() => {
        if (pendingReturn.current === wanted) disarm();
      });
    },
    [active, disarm, environment, isKey, read, readMachine, watchKey],
  );
  return useMemo(
    () => (active && served ? { served, refresh, openSettings } : { refresh, openSettings }),
    [active, served, refresh, openSettings],
  );
}

/// The setup state of a Cloud composer and the picker's Settings > Cloud > Cloud models destination.
export const CloudServedContext = createContext<
  | { served?: CloudServed; linkedClaude?: CloudServed; refresh?(): void; openSettings?(family: string): void }
  | undefined
>(undefined);
