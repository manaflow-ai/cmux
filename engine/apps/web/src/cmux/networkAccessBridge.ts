// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * Network access inside the cmux app.
 *
 * The upstream desktop shell exposes network access through `window.desktopBridge`. The cmux app
 * does not install `desktopBridge` (its other methods are desktop-shell features this page must
 * not assume), so Settings > Connections reads the network access methods from here instead. Each
 * call is a `host` message on the `cmuxEngine` handler that the app answers itself
 * (`EngineBridge.swift`, `EngineNetworkAccess.swift`); the engine never sees it, and only the app
 * changes what the engine listens on. Turning network access on is confirmed in a native sheet
 * the app shows (`networkAccessConfirmsNatively`), so the page shows no dialog of its own for it.
 */
import {
  AdvertisedEndpoint,
  type DesktopBridge,
  type DesktopServerExposureMode,
  DesktopServerExposureStateSchema,
} from "@cmux-engine/contracts";
import * as Schema from "effect/Schema";

import { callCmuxHost, isCmuxEngineBridgeAvailable } from "./bridgeTransport";

export type NetworkAccessBridge = Pick<
  DesktopBridge,
  | "getServerExposureState"
  | "setServerExposureMode"
  | "setTailscaleServeEnabled"
  | "getAdvertisedEndpoints"
>;

const decodeState = Schema.decodeUnknownSync(DesktopServerExposureStateSchema);
const decodeEndpoints = Schema.decodeUnknownSync(Schema.Array(AdvertisedEndpoint));

const cmuxNetworkAccessBridge: NetworkAccessBridge = {
  getServerExposureState: async () => decodeState(await callCmuxHost("networkAccess.getState")),
  setServerExposureMode: async (mode: DesktopServerExposureMode) =>
    decodeState(await callCmuxHost("networkAccess.setMode", { mode })),
  setTailscaleServeEnabled: async (input) =>
    decodeState(await callCmuxHost("networkAccess.setTailscaleServe", input)),
  getAdvertisedEndpoints: async () =>
    decodeEndpoints(await callCmuxHost("networkAccess.getEndpoints")),
};

/** The upstream desktop bridge when present, else the cmux app's, else none (a plain browser). */
export function getNetworkAccessBridge(): NetworkAccessBridge | undefined {
  if (typeof window === "undefined") return undefined;
  if (window.desktopBridge !== undefined) return window.desktopBridge;
  return isCmuxEngineBridgeAvailable() ? cmuxNetworkAccessBridge : undefined;
}

/** True when the cmux app confirms "on" itself in a native sheet: the page then shows no dialog. */
export function networkAccessConfirmsNatively(): boolean {
  if (typeof window === "undefined") return false;
  return window.desktopBridge === undefined && isCmuxEngineBridgeAvailable();
}
