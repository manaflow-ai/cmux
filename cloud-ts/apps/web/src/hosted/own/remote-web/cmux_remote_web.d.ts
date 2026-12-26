/* tslint:disable */
/* eslint-disable */

/**
 * Queue-based browser remote session. Each outbound item is one WebSocket
 * message. The session daemon's lines come from `next_control`, the agent
 * chats' from `next_event`.
 */
export class RemoteWebClient {
    free(): void;
    [Symbol.dispose](): void;
    acpmuxClosed(): string | undefined;
    agree(shared: Uint8Array | number[]): void;
    /**
     * A client for one circuit to an own machine: `daemon_key` is that machine's Noise key from
     * the signed-in platform answer, and `device_public` the public half of this browser's
     * enrolled device key.
     */
    static circuit(device_public: Uint8Array | number[], daemon_key: Uint8Array | number[], session_id: Uint8Array | number[], device_name: string): RemoteWebClient;
    close(): void;
    controlClosed(): string | undefined;
    heartbeats(): number;
    /**
     * Set while the client waits for `agree`.
     */
    machineEphemeral(): Uint8Array | undefined;
    /**
     * `daemon_key` is the machine's Noise key, from the signed-in platform answer.
     */
    constructor(private_key: Uint8Array | number[], daemon_key: Uint8Array | number[], session_id: Uint8Array | number[], device_name: string, grant?: string | null);
    nextBytes(): Uint8Array | undefined;
    nextControl(): Uint8Array | undefined;
    nextEvent(): Uint8Array | undefined;
    nextOutbound(): Uint8Array | undefined;
    openAcpmux(): void;
    openControl(): void;
    openService(hello: string): void;
    receive(message: Uint8Array | number[]): void;
    reconnect(): void;
    sendAcpmux(payload: Uint8Array | number[]): void;
    sendBytes(bytes: Uint8Array | number[]): void;
    sendControl(line: Uint8Array | number[]): void;
    sendHeartbeat(): void;
    serviceOpen(): boolean;
    serviceRefused(): string | undefined;
    start(): void;
    state(): string;
}

export type InitInput = RequestInfo | URL | Response | BufferSource | WebAssembly.Module;

export interface InitOutput {
    readonly memory: WebAssembly.Memory;
    readonly __wbg_remotewebclient_free: (a: number, b: number) => void;
    readonly remotewebclient_acpmuxClosed: (a: number) => [number, number];
    readonly remotewebclient_agree: (a: number, b: number, c: number) => [number, number];
    readonly remotewebclient_circuit: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number) => [number, number, number];
    readonly remotewebclient_close: (a: number) => [number, number];
    readonly remotewebclient_controlClosed: (a: number) => [number, number];
    readonly remotewebclient_heartbeats: (a: number) => number;
    readonly remotewebclient_machineEphemeral: (a: number) => [number, number];
    readonly remotewebclient_new: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number) => [number, number, number];
    readonly remotewebclient_nextBytes: (a: number) => [number, number];
    readonly remotewebclient_nextControl: (a: number) => [number, number];
    readonly remotewebclient_nextEvent: (a: number) => [number, number];
    readonly remotewebclient_nextOutbound: (a: number) => [number, number];
    readonly remotewebclient_openAcpmux: (a: number) => [number, number];
    readonly remotewebclient_openControl: (a: number) => [number, number];
    readonly remotewebclient_openService: (a: number, b: number, c: number) => [number, number];
    readonly remotewebclient_receive: (a: number, b: number, c: number) => [number, number];
    readonly remotewebclient_reconnect: (a: number) => [number, number];
    readonly remotewebclient_sendAcpmux: (a: number, b: number, c: number) => [number, number];
    readonly remotewebclient_sendBytes: (a: number, b: number, c: number) => [number, number];
    readonly remotewebclient_sendControl: (a: number, b: number, c: number) => [number, number];
    readonly remotewebclient_sendHeartbeat: (a: number) => [number, number];
    readonly remotewebclient_serviceOpen: (a: number) => number;
    readonly remotewebclient_serviceRefused: (a: number) => [number, number];
    readonly remotewebclient_start: (a: number) => [number, number];
    readonly remotewebclient_state: (a: number) => [number, number];
    readonly __wbindgen_exn_store: (a: number) => void;
    readonly __externref_table_alloc: () => number;
    readonly __wbindgen_externrefs: WebAssembly.Table;
    readonly __wbindgen_free: (a: number, b: number, c: number) => void;
    readonly __wbindgen_malloc: (a: number, b: number) => number;
    readonly __externref_table_dealloc: (a: number) => void;
    readonly __wbindgen_realloc: (a: number, b: number, c: number, d: number) => number;
    readonly __wbindgen_start: () => void;
}

export type SyncInitInput = BufferSource | WebAssembly.Module;

/**
 * Instantiates the given `module`, which can either be bytes or
 * a precompiled `WebAssembly.Module`.
 *
 * @param {{ module: SyncInitInput }} module - Passing `SyncInitInput` directly is deprecated.
 *
 * @returns {InitOutput}
 */
export function initSync(module: { module: SyncInitInput } | SyncInitInput): InitOutput;

/**
 * If `module_or_path` is {RequestInfo} or {URL}, makes a request and
 * for everything else, calls `WebAssembly.instantiate` directly.
 *
 * @param {{ module_or_path: InitInput | Promise<InitInput> }} module_or_path - Passing `InitInput` directly is deprecated.
 *
 * @returns {Promise<InitOutput>}
 */
export default function __wbg_init (module_or_path?: { module_or_path: InitInput | Promise<InitInput> } | InitInput | Promise<InitInput>): Promise<InitOutput>;
