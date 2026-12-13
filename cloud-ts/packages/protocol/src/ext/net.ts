// Byte tunnels to a machine: TCP to a port on it (port forward, preview) and SSH. A tunnel is
// a stream channel (see bin.ts) opened with `connect`; both directions are flow controlled.

export const NET_NS = "net";

/** `connect`: `target: "ssh"` means the machine's sshd, started on demand when none is configured. */
export type NetConnect = { chan: number; port?: number; target?: "ssh"; host?: string };
export type NetConnected = { port: number };

/** `ssh.authorize`: let `publicKey` log in until `expiresAt` (an authorized_keys line with expiry-time). */
export type SshAuthorize = { publicKey: string; ttlSec: number };
export type SshAuthorized = { user: string; port: number; hostKey: string; expiresAt: number; mode: "private" | "system" };

/** What `POST /v1/machines/:id/ssh` answers. `privateKey` is set when the request brought no public key. */
export type SshAccess = SshAuthorized & {
  machineId: string;
  host: string; // the host name the known_hosts line is for
  publicKey: string;
  privateKey?: string;
  knownHosts: string;
};

/** `http`: a GET against a port on the machine; the answer comes first, then the body on `chan`. */
export type NetHttp = { chan: number; port: number; path: string; headers?: Record<string, string> };
export type NetHttpStarted = { status: number; headers: Record<string, string> };

export type NetClosed = { chan: number; error?: string };
