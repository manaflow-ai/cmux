import { useEffect, useMemo, useState } from "react";
import { gatedPlaceModes } from "../autoCloudLab";
import { useAutoCloudLab } from "../chatDisplay";
import { callNative } from "../callNative";
import { useCloudPlan } from "../cloudMachines";
import { useHeaderState } from "../header/headerState";
import { keepCountOf, useKeepCountShown, type KeepCount } from "../keep-count/keepCount";
import { useCloudV2Place, type CloudV2Chat } from "../cloudV2Place";
import { placeActions } from "../place/usePlace";
import { useCloudToggleOn } from "./useCloudToggleOn";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";

/** Most cloud hybrid keep-count replies retained in LRU order. */
export const MAX_KEEP_COUNT_CACHE = 64;

const keepCountCache = new Map<string, KeepCount>();
const keepCountInFlight = new Map<string, Promise<KeepCount | undefined>>();

function rememberKeepCount(key: string, count: KeepCount): void {
  keepCountCache.delete(key);
  keepCountCache.set(key, count);
  while (keepCountCache.size > MAX_KEEP_COUNT_CACHE) {
    keepCountCache.delete(keepCountCache.keys().next().value!);
  }
}

export function keepCountCacheStats(): { entries: number } {
  return { entries: keepCountCache.size };
}

export function resetKeepCountCacheForTest(): void {
  keepCountCache.clear();
  keepCountInFlight.clear();
}

function keepCountKey(plan: string | null, kept: number, on: boolean): string {
  return `${plan === null ? "-" : `${plan.length}:${plan}`}|${kept}|${on ? 1 : 0}`;
}

function readKeepCount(key: string, params: Record<string, unknown>): Promise<KeepCount | undefined> {
  const cached = keepCountCache.get(key);
  if (cached) {
    keepCountCache.delete(key);
    keepCountCache.set(key, cached);
    return Promise.resolve(cached);
  }
  const existing = keepCountInFlight.get(key);
  if (existing) return existing;
  const request = callNative<unknown>("cloud.hybrid.keepCount", params)
    .then(keepCountOf)
    .catch(() => undefined)
    .then((count) => {
      if (count) rememberKeepCount(key, count);
      return count;
    })
    .finally(() => keepCountInFlight.delete(key));
  keepCountInFlight.set(key, request);
  return request;
}

/// Session Info's cloud control for the tab's own chat: where it may run, and Keep Running with the plan's slots when the
/// app sends `keep` (a known plan) under Cloud Toggle; without it there is no `setLit`, so that row is not drawn.
/// With the app's offered choices (`place.modes`) the control carries `modes`: the machine row picks Local, AutoCloud or
/// Cloud (SessionInfoCloud.tsx `MachinePlace`). On for everyone, no setting (Leo, 2026-12-01: "this is not an experiment.
/// dont do off by default"); a person without a plan sees the choices with the gate's line (Rust `priority::control`'s
/// `blocked`). The chat's move (`place.move`) and its Cancel and Retry come along, the same state the composer's chip
/// reads. The app decides what a pick does (`chatPlace.set`); this hook only reads and forwards.
export function useSessionInfoCloud(
  session: string | undefined,
  say?: (text: string) => void,
  own?: CloudV2Chat,
): SessionInfoCloudControl | undefined {
  const toggle = useCloudToggleOn();
  const keepCountShown = useKeepCountShown();
  const cloudPlan = useCloudPlan();
  const header = useHeaderState();
  const lab = useAutoCloudLab();
  // Cloud v2 (cloudV2Place.ts): the bridge's word of where the chat runs and the move the page runs for it.
  // `own`: the chat on screen as its summary says it, so a bridge chat never reads the app's place and a
  // non-bridge remote/Cloud/SSH chat is never overwritten to `local`.
  const ownBridge = own?.onBridge === true;
  const ownRemote = own?.remote === true;
  const ownPlace = own?.moved?.place;
  const ownPolicy = own?.moved?.policy;
  const ownChat = useMemo<CloudV2Chat | undefined>(() => {
    if (ownBridge) {
      const chat: CloudV2Chat = { onBridge: true };
      if (ownPlace && ownPolicy) chat.moved = { place: ownPlace, policy: ownPolicy };
      return chat;
    }
    return ownRemote ? { onBridge: false, remote: true } : undefined;
  }, [ownBridge, ownRemote, ownPlace, ownPolicy]);
  const place = useCloudV2Place(header.place, session, lab, ownChat);
  const keep = place?.keep;
  const keepOn = keep ? keep.lit || keep.waiting === true : undefined;
  const countKey =
    keepCountShown && session && keep ? keepCountKey(cloudPlan.id, keep.used, keepOn === true) : undefined;
  const [loadedKeepCount, setLoadedKeepCount] = useState<{ key: string; value: KeepCount } | undefined>(() => {
    const cached = countKey ? keepCountCache.get(countKey) : undefined;
    return countKey && cached ? { key: countKey, value: cached } : undefined;
  });
  const [trackedKeepKey, setTrackedKeepKey] = useState(countKey);
  if (trackedKeepKey !== countKey) {
    setTrackedKeepKey(countKey);
    const cached = countKey ? keepCountCache.get(countKey) : undefined;
    if (cached && countKey) {
      setLoadedKeepCount({ key: countKey, value: cached });
    } else if (loadedKeepCount !== undefined) {
      setLoadedKeepCount(undefined);
    }
  }
  useEffect(() => {
    if (!countKey || !session || !keep) return;
    const params: Record<string, unknown> = {
      kept: keep.used,
      on: keepOn === true,
    };
    if (cloudPlan.id) params.plan = cloudPlan.id;
    const cached = keepCountCache.get(countKey);
    if (cached) {
      keepCountCache.delete(countKey);
      keepCountCache.set(countKey, cached);
      setLoadedKeepCount((prev) =>
        prev?.key === countKey && prev.value === cached ? prev : { key: countKey, value: cached },
      );
      return;
    }
    let current = true;
    void readKeepCount(countKey, params).then((value) => {
      if (current && value) setLoadedKeepCount({ key: countKey, value });
    });
    return () => {
      current = false;
    };
  }, [cloudPlan.id, countKey, keep, keepOn, session]);
  const keepCount = countKey && loadedKeepCount?.key === countKey ? loadedKeepCount.value : undefined;
  return useMemo(() => {
    if (!place || !session) return undefined;
    // The app's offered list is authoritative. The legacy Labs argument remains for older payloads.
    const offered = place.modes?.length ? gatedPlaceModes(place.modes, lab) : [];
    const modes = offered.length ? offered : undefined;
    if (!toggle && !modes) return undefined;
    const actions = placeActions(session, say);
    const keep = toggle ? place.keep : undefined;
    // The move is this chat's only: the header's place follows the tab, and a move names its own chat.
    const move = place.move && (!place.move.session || place.move.session === session) ? place.move : undefined;
    const control: SessionInfoCloudControl = keep
      ? {
          view: {
            lit: keep.lit,
            waiting: keep.waiting,
            pin: place.mode,
            at: place.at,
            used: keep.used,
            total: keep.total,
          },
          setLit: (on: boolean) => actions.setPriority(on ? "high" : "normal"),
          setPin: actions.setMode,
          cancel: actions.cancel,
          retry: actions.retry,
        }
      : {
          view: { lit: false, pin: place.mode, at: place.at, used: 0, total: 0 },
          setPin: actions.setMode,
          cancel: actions.cancel,
          retry: actions.retry,
        };
    if (modes) control.modes = modes;
    if (place.blocked) control.blocked = place.blocked;
    if (move) control.move = move;
    if (say) control.say = say;
    if (keepCount) control.keepCount = keepCount;
    return control;
  }, [toggle, lab, place, session, say, keepCount]);
}
