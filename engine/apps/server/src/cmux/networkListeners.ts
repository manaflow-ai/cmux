// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
// @effect-diagnostics nodeBuiltinImport:off - the listeners are plain node:net servers that hand
// their connections to the node:http server.
/**
 * cmux network access: private-network listeners next to the loopback server.
 *
 * The desktop app keeps the server on 127.0.0.1 (its own connection) and, when the person turns
 * network access on, adds `networkListenPort` to the bootstrap. This module then listens on that
 * port on each private IPv4 address of this machine, and nowhere else:
 *
 * - `lan`: an RFC 1918 address (10/8, 172.16/12, 192.168/16) of an Ethernet or Wi-Fi interface,
 *   by name (`LAN_INTERFACE`): `en*` (macOS Wi-Fi, Ethernet and USB or Thunderbolt adapters; Linux
 *   `enp*`/`ens*`/`eno*`), `eth*` and `wl*`. Tunnels and VPNs (`utun*`, `ppp*`, `ipsec*`, `gpd*`,
 *   `feth*`, `wg*`), VM and container bridges (`bridge*`, `vnic*`, `vmnet*`, `docker*`, `veth*`) and
 *   AirDrop links (`awdl*`, `llw*`) never match, so their private addresses get no listener.
 * - `tailnet`: a 100.64/10 address of a Tailscale interface (named `tailscale*`, or carrying a
 *   Tailscale `fd7a:115c:a1e0::/48` address).
 *
 * No wildcard address is bound, so a public address of this machine has no listener. A connection
 * whose remote end is not private either (a router port forward) is closed before a byte is read.
 * Every accepted connection is handed to the same node:http server as loopback ones, so it gets the
 * same authentication: nothing but the environment descriptor, the web client and the pairing
 * exchange answers without a paired credential.
 *
 * The addresses are read again on SIGHUP (the app sends it when the network changes), so a new
 * Wi-Fi network or DHCP lease does not need a restart. Each change is announced to the app on the
 * control descriptor (`networkListeners`). Turning network access off restarts the server without
 * `networkListenPort`, which closes every listener and connection at once.
 */
import type * as NodeHttp from "node:http";
import * as NodeNet from "node:net";
import * as NodeOS from "node:os";

import type { DesktopTelemetryNetworkListener } from "@cmux-engine/contracts";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as Semaphore from "effect/Semaphore";

import * as ServerConfig from "../config.ts";
import * as DesktopTelemetryReceiver from "../resourceTelemetry/DesktopTelemetryReceiver.ts";
import { forkParked } from "../serverActivation.ts";
import { acceptsPrivateNetworkConnection } from "../startupAccess.ts";

type NetworkInterfaces = ReturnType<typeof NodeOS.networkInterfaces>;
type ListenerKind = DesktopTelemetryNetworkListener["kind"];

/** The only interfaces whose private addresses count as the LAN: Ethernet and Wi-Fi, by name. */
const LAN_INTERFACE = /^(en|eth|wl)/;
const TAILSCALE_INTERFACE = /^tailscale/i;
const TAILSCALE_IPV6 = /^fd7a:115c:a1e0:/i;

const ipv4Parts = (address: string): ReadonlyArray<number> | null => {
  if (!NodeNet.isIPv4(address)) return null;
  return address.split(".").map((part) => Number(part));
};

/** 10/8, 172.16/12, 192.168/16. */
export const isRfc1918Address = (address: string): boolean => {
  const parts = ipv4Parts(address);
  if (parts === null) return false;
  const [a, b] = parts as [number, number];
  return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
};

/** 100.64/10, the range Tailscale assigns tailnet addresses from. */
const isTailnetRangeAddress = (address: string): boolean => {
  const parts = ipv4Parts(address);
  if (parts === null) return false;
  const [a, b] = parts as [number, number];
  return a === 100 && b >= 64 && b <= 127;
};

export interface NetworkListenTarget {
  readonly host: string;
  readonly kind: ListenerKind;
}

/** The addresses a network-access server listens on, from `interfaces` (see the module comment). */
export const selectNetworkListenTargets = (
  interfaces: NetworkInterfaces,
): ReadonlyArray<NetworkListenTarget> => {
  const targets = new Map<string, NetworkListenTarget>();
  for (const [name, addresses] of Object.entries(interfaces)) {
    if (addresses === undefined) continue;
    const tailscale =
      TAILSCALE_INTERFACE.test(name) ||
      addresses.some(
        (address) => address.family === "IPv6" && TAILSCALE_IPV6.test(address.address),
      );
    for (const address of addresses) {
      if (address.internal || address.family !== "IPv4") continue;
      if (tailscale && isTailnetRangeAddress(address.address)) {
        targets.set(address.address, { host: address.address, kind: "tailnet" });
      } else if (!tailscale && LAN_INTERFACE.test(name) && isRfc1918Address(address.address)) {
        targets.set(address.address, { host: address.address, kind: "lan" });
      }
    }
  }
  return [...targets.values()];
};

let primaryServer: NodeHttp.Server | undefined;

/** Records the server the private-network listeners hand their connections to. */
export const attachPrimaryServer = <S extends NodeHttp.Server>(server: S): S => {
  primaryServer = server;
  return server;
};

interface OpenListener {
  readonly target: NetworkListenTarget;
  readonly server: NodeNet.Server;
  readonly sockets: Set<NodeNet.Socket>;
}

type OpenResult =
  | { readonly _tag: "open"; readonly listener: OpenListener }
  | { readonly _tag: "failed"; readonly code: string };

const open = (target: NetworkListenTarget, port: number) =>
  Effect.callback<OpenResult>((resume) => {
    const sockets = new Set<NodeNet.Socket>();
    const server = NodeNet.createServer((socket) => {
      const http = primaryServer;
      // Both ends private: a router port forward hands a public client to a private address.
      if (http === undefined || !acceptsPrivateNetworkConnection(socket)) {
        socket.destroy();
        return;
      }
      sockets.add(socket);
      socket.once("close", () => sockets.delete(socket));
      // node:http documents this injection: the socket is served like one it accepted itself.
      http.emit("connection", socket);
    });
    const onError = (error: NodeJS.ErrnoException) => {
      server.close();
      resume(Effect.succeed({ _tag: "failed", code: error.code ?? error.message }));
    };
    server.once("error", onError);
    server.listen({ host: target.host, port, exclusive: true }, () => {
      server.off("error", onError);
      // A later error (the address went away) only ends this listener; the next reconcile reopens it.
      server.on("error", () => close({ target, server, sockets }));
      resume(Effect.succeed({ _tag: "open", listener: { target, server, sockets } }));
    });
  });

const close = (listener: OpenListener) => {
  listener.server.close();
  for (const socket of listener.sockets) socket.destroy();
  listener.sockets.clear();
};

/** @public */
export const layer = Layer.effectDiscard(
  Effect.gen(function* () {
    const config = yield* ServerConfig.ServerConfig;
    const port = config.networkListenPort;
    if (port === undefined) return;
    const receiver = yield* DesktopTelemetryReceiver.DesktopTelemetryReceiver;
    const listeners = new Map<string, OpenListener>();
    const permit = yield* Semaphore.make(1);
    // Set by the release, under the permit: a SIGHUP reconcile after it opens nothing.
    let closed = false;

    const reconcile = permit.withPermits(1)(
      Effect.gen(function* () {
        if (closed) return;
        const wanted = selectNetworkListenTargets(NodeOS.networkInterfaces());
        const wantedHosts = new Set(wanted.map((target) => target.host));
        for (const [host, listener] of listeners) {
          if (wantedHosts.has(host) && listener.server.listening) continue;
          close(listener);
          listeners.delete(host);
        }
        const failed: Array<NetworkListenTarget & { readonly code: string }> = [];
        for (const target of wanted) {
          if (listeners.has(target.host)) continue;
          const result = yield* open(target, port);
          if (result._tag === "open") listeners.set(target.host, result.listener);
          else failed.push({ ...target, code: result.code });
        }
        const listening = [...listeners.values()].map(({ target }) => target);
        yield* Effect.logInfo("network access listeners", { port, listening, failed });
        yield* receiver
          .announceNetworkListeners({ port, listening, failed })
          .pipe(
            Effect.catch((cause) =>
              Effect.logWarning("could not announce the network access listeners", { cause }),
            ),
          );
      }),
    ).pipe(Effect.withSpan("cmux.networkListeners.reconcile"));

    const runFork = Effect.runForkWith(yield* Effect.context<never>());
    const onSignal = () => void runFork(reconcile);
    yield* Effect.acquireRelease(
      Effect.sync(() => process.on("SIGHUP", onSignal)),
      () =>
        // Under the permit, so a reconcile in flight finishes before every listener closes.
        permit.withPermits(1)(
          Effect.sync(() => {
            closed = true;
            process.off("SIGHUP", onSignal);
            for (const listener of listeners.values()) close(listener);
            listeners.clear();
          }),
        ),
    );
    // After activation: until then the server answers nothing but "starting".
    yield* forkParked(reconcile);
  }),
);
