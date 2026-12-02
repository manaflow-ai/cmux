import type { Ext, FromMachine } from "@cloud-ts/protocol";
import type { AgentSession } from "../agents/types.ts";

/** What a machine extension can use. */
export type MachineApi = {
  machineId: string;
  home: string; // the machine user's home
  chatsDir: string; // ~/chats
  send(m: FromMachine): void;
  /** Binary frame to the control plane's feature `ns`; false (and dropped) while the link is down. */
  sendBin(ns: string, payload: Uint8Array): boolean;
  /** Answer an Ext request (`id` set) with `${type}.result`; pass `{ error }` to fail it. */
  reply(req: Ext, body: unknown): void;
  sessions: ReadonlyMap<string, AgentSession>;
};

/**
 * A machine-side area, one file per namespace under ext/, listed once in ext/index.ts. It
 * handles Ext messages for its `ns` (the control plane's matching Feature sends them).
 */
export interface MachineExt {
  readonly ns: string;
  init?(api: MachineApi): void | Promise<void>;
  handle(msg: Ext, api: MachineApi): void | Promise<void>;
  /** A binary frame for this namespace (see protocol/src/ext/bin.ts). */
  handleBin?(payload: Uint8Array, api: MachineApi): void;
  shutdown?(): void;
}
