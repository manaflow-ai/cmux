// Reads and changes for the selected machine's detail: its snapshots and this Mac's port forwards
// (the Files section is files.ts). Each section is read when the machine is selected and re-read
// after a change the owner confirmed (or after a native confirmation the user accepted). No polling.
// A reply for an older selection is dropped. A section whose op the owner does not serve yet is
// reported to the host (`unsupported`), which shows "Not available yet" for it. A native delete
// answered `cmux.cloud.not_found` found the item gone: the section is read again and no error shows.
// Snapshot create and delete are origin user at the server (a snapshot counts against the plan's
// saved limit): they run as native actions.
import { isPageError, type PageClient } from "../shared/pageClient";
import { connectionFailure } from "./connectionFailure";
import type { FilesView } from "./files";
import {
  ACTION_RUN,
  CloudActions,
  CloudOps,
  HostActions,
  isGone,
  isUnsupported,
  type ActionRunResult,
  type BrowserRoute,
  type BrowserTabOpenArgs,
  type CloudSnapshot,
  type PortChanged,
  type PortForward,
  type PortForwardScheme,
  type PortListResult,
  type SnapshotListResult,
} from "./ops";
import { createPreviewShare, revokePreviewShare, type PreviewShare } from "./previewShare";

export type PortAction = "forward" | "close" | "browser" | "share" | "revoke";
export interface PendingPort {
  port: number;
  action: PortAction;
}

export interface MachineDetail {
  machine: string;
  loading: boolean;
  snapshots?: CloudSnapshot[];
  /** This Mac's forwards to the machine (`cloud.port.list`). */
  ports?: PortForward[];
  /** Actions stay pending through their host call and reconciliation, independently per port. */
  pendingPorts?: readonly PendingPort[];
  /** The last `cloud.browser.open` answer: its URL shows even when the host cannot open a tab. */
  browser?: BrowserRoute;
  /** The host refused the proxied tab for `browser` (typed error); nothing was opened. */
  browserRefused?: boolean;
  /** One anonymous preview link per port, kept only to offer Revoke in this view. */
  sharedPreviews?: Record<number, PreviewShare>;
  /** The Files section; read on demand (files.ts), never on selection. */
  files?: FilesView;
}

export type DetailSection = "snapshots" | "ports";

const SECTIONS: readonly DetailSection[] = ["snapshots", "ports"];

/** The read op behind each section. */
export const SECTION_OPS: Record<DetailSection, string> = {
  snapshots: CloudOps.snapshotList,
  ports: CloudOps.portList,
};

export interface DetailHost {
  get(): MachineDetail | undefined;
  set(detail: MachineDetail | undefined): void;
  fail(error: unknown): void;
  /** The owner does not serve `op` yet. */
  unsupported(op: string): void;
  /** A typed plan refusal (`plan_required`, `quota_exceeded`, `size_locked`) was shown; true = handled. */
  planRefused(error: unknown): boolean;
  /** A confirmed change that may move the plan's usage: the page reads the plan again. */
  usageChanged(): void;
  canChange(): boolean;
  key(): string;
}

export class DetailReader {
  private generation = 0;
  // Selection guards separate machines. These counters order reads within the same selection.
  private readonly reloads: Record<DetailSection, number> = { ports: 0, snapshots: 0 };
  private readonly interrupted: DetailSection[] = [];
  private portRevision = 0;
  private readonly portChanges = new Map<number, { revision: number; forward: PortForward | null }>();
  private readonly portActions = new Map<string, PendingPort & { machine: string }>();
  /** Anonymous links survive a detail reload and a trip to another machine, but never leave memory. */
  private readonly sharedByMachine = new Map<string, Record<number, PreviewShare>>();

  constructor(
    private readonly client: PageClient | null,
    private readonly host: DetailHost,
  ) {}

  async load(machine: string | undefined): Promise<void> {
    const generation = ++this.generation;
    const previous = this.host.get();
    if (previous?.machine && previous.sharedPreviews)
      this.sharedByMachine.set(previous.machine, previous.sharedPreviews);
    this.interrupted.length = 0;
    this.portChanges.clear();
    if (!machine || !this.client) {
      this.portActions.clear();
      this.host.set(undefined);
      return;
    }
    const portRevision = this.portRevision;
    this.host.set({
      machine,
      loading: true,
      sharedPreviews: this.sharedByMachine.get(machine),
      pendingPorts: this.pendingPorts(machine),
    });
    const atSelection = { ...this.reloads };
    const results = await Promise.allSettled(SECTIONS.map((section) => this.read(section, machine)));
    if (generation !== this.generation) return;
    // Keep what Browse, a forward or Open in browser wrote while the sections were read.
    const during = this.host.get();
    const kept =
      during?.machine === machine
        ? {
            files: during.files,
            browser: during.browser,
            browserRefused: during.browserRefused,
            sharedPreviews: during.sharedPreviews ?? this.sharedByMachine.get(machine),
          }
        : {};
    const detail: MachineDetail = { machine, loading: false, ...kept, pendingPorts: this.pendingPorts(machine) };
    let disconnected: unknown;
    let failed: unknown;
    SECTIONS.forEach((section, index) => {
      if (this.reloads[section] !== atSelection[section]) {
        Object.assign(detail, { [section]: during?.[section] });
        return;
      }
      const result = results[index];
      if (result.status === "fulfilled") {
        if (section === "ports") {
          detail.ports = this.mergePorts(result.value as PortForward[], portRevision);
        } else Object.assign(detail, { [section]: result.value });
      } else if (isUnsupported(result.reason)) this.host.unsupported(SECTION_OPS[section]);
      else if (connectionFailure(result.reason) === "disconnected") {
        this.interrupted.push(section);
        disconnected ??= result.reason;
      } else failed ??= result.reason;
    });
    this.host.set(detail);
    // Arm recovery even when a different section returned an owner error. Keep that error for the banner.
    if (disconnected !== undefined) this.host.fail(disconnected);
    if (failed !== undefined) this.host.fail(failed);
  }

  /** The same selection survives a lost link, so select() won't read it again. Retry each
   * interrupted selection read once, never a mutation or a section that already answered. */
  retryInterrupted(): void {
    if (!this.host.canChange()) return;
    for (const section of this.interrupted.splice(0)) void this.reload(section);
  }

  async reload(section: DetailSection, changedPort?: number): Promise<void> {
    const current = this.host.get();
    if (!current || !this.client) return;
    const generation = this.generation;
    const revision = ++this.reloads[section];
    const currentRead = () => generation === this.generation && revision === this.reloads[section];
    const portRevision = this.portRevision;
    try {
      const value = await this.read(section, current.machine);
      const latest = this.host.get();
      if (!currentRead() || !latest) return;
      const resolved = section === "ports" ? this.mergePorts(value as PortForward[], portRevision) : value;
      if (section === "ports" && changedPort !== undefined) {
        // A selection load can still be waiting on another section with an
        // older port list; preserve this authoritative mutation reconciliation.
        const forward = (resolved as PortForward[]).find((item) => item.port === changedPort) ?? null;
        this.portChanges.set(changedPort, { revision: ++this.portRevision, forward });
      }
      this.host.set({ ...latest, [section]: resolved });
    } catch (error) {
      if (currentRead()) this.reject(SECTION_OPS[section], error);
    }
  }

  /** Bumped by each selection: a reply started under an older one is dropped (files.ts too). */
  get epoch(): number {
    return this.generation;
  }

  /** `cloud.snapshot.create {machine, name?}`: counts against `max_saved`, so a person confirms it. */
  createSnapshot(machine: string, name?: string): Promise<void> {
    return this.native(CloudOps.snapshotCreate, { machine, ...(name ? { name } : {}) }, "snapshots");
  }

  /** `cloud.snapshot.delete {snapshot}`. */
  deleteSnapshot(snapshot: string): Promise<void> {
    return this.native(CloudOps.snapshotDelete, { snapshot }, "snapshots");
  }

  /** Forwards a port of the machine to 127.0.0.1 on this Mac; the answer includes its URL. */
  forwardPort(machine: string, port: number, scheme: PortForwardScheme = "http"): Promise<boolean> {
    return this.portAction(machine, port, "forward", async () => {
      const forward = await this.change<PortForward>(CloudOps.portForward, { machine, port, scheme });
      const latest = this.host.get();
      if (!forward?.localPort || latest?.machine !== machine) return false;
      this.portChanges.set(forward.port, { revision: ++this.portRevision, forward });
      const existing = latest.ports ?? [];
      const index = existing.findIndex((f) => f.port === forward.port);
      const ports = index >= 0 ? existing.map((f, i) => (i === index ? forward : f)) : [...existing, forward];
      this.host.set({ ...latest, ports });
      return true;
    });
  }

  /**
   * Applies one `cmux.cloud.port.changed` event for the currently selected machine: a link drop
   * marks a matching forward down in place and clears a dead browser proxy route. Generation-fenced
   * so a delayed event from an older link can never downgrade a newer active forward or route.
   */
  onPortChanged(event: PortChanged): void {
    if (!event?.machine || event.state !== "down") return;
    const current = this.host.get();
    if (current?.machine !== event.machine) return;
    if (event.kind === "browser") {
      if (current.browser?.machine === event.machine && current.browser.generation <= event.generation) {
        this.host.set({ ...current, browser: undefined, browserRefused: undefined });
      }
      return;
    }
    if (event.kind !== "forward" || typeof event.port !== "number") return;
    const existing = current.ports?.find((f) => f.port === event.port);
    if (existing && existing.generation > event.generation) return;
    const recorded = this.portChanges.get(event.port)?.forward;
    if (recorded && recorded.generation > event.generation) return;
    const scheme: PortForwardScheme = event.scheme ?? existing?.scheme ?? "http";
    const localPort = event.localPort ?? existing?.localPort ?? 0;
    const down: PortForward = {
      machine: event.machine,
      port: event.port,
      host: event.host ?? existing?.host ?? "127.0.0.1",
      localPort,
      scheme,
      url: event.url ?? existing?.url ?? `${scheme}://127.0.0.1:${localPort}/`,
      generation: event.generation,
      state: "down",
      reason: event.reason ?? null,
    };
    this.portChanges.set(event.port, { revision: ++this.portRevision, forward: down });
    if (!existing || !current.ports) return;
    const ports = current.ports.map((f) => (f.port === event.port ? down : f));
    this.host.set({ ...current, ports });
  }

  closePort(machine: string, port: number): Promise<boolean> {
    return this.portAction(machine, port, "close", async () => {
      const closed = await this.change(CloudOps.portClose, { machine, port });
      if (closed === undefined) return false;
      this.portChanges.set(port, { revision: ++this.portRevision, forward: null });
      await this.reload("ports");
      return true;
    });
  }

  /**
   * Asks the server for a proxy route to the machine's localhost and shows its URL, then asks the
   * browser host for a CEF tab whose machine store carries the proxy (HostActions.browserTabOpen).
   * A host that does not serve the action yet shows "Not available yet". A typed refusal (CEF
   * unavailable, or WebKit refused the proxied configuration) shows `browserRefused`: the page never
   * retries in WebKit and never opens the URL without the proxy, which would load this Mac's
   * localhost. The URL stays visible in both cases.
   */
  openBrowser(machine: string, port: number, machineName: string): Promise<boolean> {
    return this.portAction(machine, port, "browser", async () => {
      const generation = this.generation;
      const route = await this.change<BrowserRoute>(CloudOps.browserOpen, { machine, port });
      const latest = this.host.get();
      if (!route?.url || latest?.machine !== machine) return false;
      this.host.set({ ...latest, browser: route, browserRefused: undefined });
      const args: BrowserTabOpenArgs = {
        url: route.url,
        incarnation: route.incarnation,
        generation: route.generation,
        machineStore: { machine: route.machine, machineName, proxy: route.proxy },
        engine: "cef",
      };
      try {
        const result = await this.client!.call<ActionRunResult | null>(ACTION_RUN, {
          action: HostActions.browserTabOpen,
          args,
        });
        return result?.confirmed !== false;
      } catch (error) {
        if (generation !== this.generation) return false;
        if (isUnsupported(error) || (isPageError(error) && error.code === "cmux.protocol.transport")) {
          this.reject(HostActions.browserTabOpen, error);
        } else {
          const current = this.host.get();
          if (current?.machine === machine && current.browser === route)
            this.host.set({ ...current, browserRefused: true });
        }
        return false;
      }
    });
  }

  /** Creates and copies a one-day anonymous preview link, then leaves Revoke visible. */
  sharePreview(machine: string, port: number): Promise<boolean> {
    const generation = this.generation;
    return this.portAction(machine, port, "share", async () => {
      const shared = await createPreviewShare(this.client!, machine, port);
      const latest = this.host.get();
      if (!shared) return false;
      // The platform has already created a bearer link even if this selection
      // changed while the request was in flight. Keep it in the per-machine
      // cache so returning to the machine still offers Revoke.
      const sharedPreviews = { ...this.sharedByMachine.get(machine), ...latest?.sharedPreviews, [port]: shared };
      this.sharedByMachine.set(machine, sharedPreviews);
      // If the user has already returned to this machine, surface the link
      // immediately even though the request started in an older selection.
      // The link is revocable and must never disappear just because its answer
      // arrived late.
      if (latest?.machine === machine) this.host.set({ ...latest, sharedPreviews });
      return generation === this.generation && latest?.machine === machine;
    });
  }

  /** Revokes the link currently shown on a preview port. */
  revokePreview(machine: string, port: number, linkId: string): Promise<boolean> {
    const generation = this.generation;
    return this.portAction(machine, port, "revoke", async () => {
      if (!(await revokePreviewShare(this.client!, machine, port, linkId))) return false;
      const latest = this.host.get();
      if (generation !== this.generation || latest?.machine !== machine) return false;
      const sharedPreviews = { ...this.sharedByMachine.get(machine), ...latest.sharedPreviews };
      delete sharedPreviews[port];
      this.sharedByMachine.set(machine, sharedPreviews);
      this.host.set({ ...latest, sharedPreviews });
      return true;
    });
  }

  private mergePorts(ports: PortForward[], readRevision: number): PortForward[] {
    const merged = new Map<number, PortForward>();
    for (let i = 0; i < ports.length; i += 1) {
      const forward = ports[i]!;
      merged.set(forward.port, forward);
    }
    for (const [port, { revision, forward }] of this.portChanges) {
      if (revision <= readRevision) continue;
      if (!forward) {
        merged.delete(port);
        continue;
      }
      const listed = merged.get(port);
      if (listed && listed.generation > forward.generation) continue;
      if (forward.state === "down" && !listed) continue;
      merged.set(port, forward);
    }
    const out: PortForward[] = [];
    for (const forward of merged.values()) out.push(forward);
    return out;
  }

  private pendingPorts(machine: string): PendingPort[] {
    const out: PendingPort[] = [];
    for (const pending of this.portActions.values()) {
      if (pending.machine === machine) out.push(pending);
    }
    return out;
  }

  /** Lock synchronously, including conflicting actions on the same port, before any host call. */
  private async portAction(
    machine: string,
    port: number,
    action: PortAction,
    run: () => Promise<boolean>,
  ): Promise<boolean> {
    const current = this.host.get();
    const key = `${machine.length}:${machine}|${port}`;
    if (!this.client || !this.host.canChange() || current?.machine !== machine || this.portActions.has(key))
      return false;
    const generation = this.generation;
    const pending = { machine, port, action };
    this.portActions.set(key, pending);
    this.host.set({ ...current, pendingPorts: this.pendingPorts(machine) });
    try {
      const accepted = await run();
      // A parked mutation may finish after A → B → A loaded a list from before
      // the effect. Its old answer is discarded, but the current selection must
      // reconcile with the host before the pending guard is released.
      if (
        generation !== this.generation &&
        action !== "browser" &&
        action !== "share" &&
        action !== "revoke" &&
        this.host.get()?.machine === machine
      )
        await this.reload("ports", port);
      return accepted && generation === this.generation;
    } catch (error) {
      // A shared action can fail before it reaches `change`, and the page must
      // turn that rejection into the normal banner/unavailable path rather
      // than leaking an unhandled promise from a button click. Late errors
      // belong to the old selection and are intentionally dropped.
      if (generation === this.generation) this.reject(this.portActionOp(action), error);
      return false;
    } finally {
      // A session reset can start a new action at the same key before the old call settles.
      if (this.portActions.get(key) === pending) {
        this.portActions.delete(key);
        const latest = this.host.get();
        if (latest?.machine === machine) this.host.set({ ...latest, pendingPorts: this.pendingPorts(machine) });
      }
    }
  }

  private portActionOp(action: PortAction): string {
    switch (action) {
      case "share":
        return CloudActions.previewShare;
      case "revoke":
        return CloudActions.previewRevoke;
      case "browser":
        return HostActions.browserTabOpen;
      case "forward":
        return CloudOps.portForward;
      case "close":
        return CloudOps.portClose;
    }
  }

  /** A change the host confirms natively; the page re-reads the section only after a yes. */
  async native(action: string, args: Record<string, unknown>, section?: DetailSection): Promise<void> {
    if (!this.client || !this.host.canChange()) return;
    try {
      const result = await this.client.call<ActionRunResult | null>(ACTION_RUN, {
        action,
        args: { ...args, idempotency_key: this.host.key() },
      });
      if (result?.confirmed === false) return;
      this.host.usageChanged();
      if (section) await this.reload(section);
    } catch (error) {
      // Already gone: the outcome the person asked for.
      if (isGone(error)) {
        if (section) await this.reload(section);
      } else if (!this.host.planRefused(error)) this.reject(action, error);
    }
  }

  /**
   * Sends one mutation with a new key; answers the owner's result (null when it answered nothing),
   * or undefined after a reject or when no change may be sent.
   */
  private async change<R = unknown>(op: string, params: Record<string, unknown>): Promise<R | null | undefined> {
    if (!this.client || !this.host.canChange()) return undefined;
    const generation = this.generation;
    try {
      const result = await this.client.call<R>(op, { ...params, idempotency_key: this.host.key() });
      return generation === this.generation ? (result ?? null) : undefined;
    } catch (error) {
      if (generation === this.generation) this.reject(op, error);
      return undefined;
    }
  }

  private reject(op: string, error: unknown): void {
    if (isUnsupported(error)) this.host.unsupported(op);
    else this.host.fail(error);
  }

  private read(section: DetailSection, machine: string): Promise<unknown> {
    const client = this.client!;
    switch (section) {
      case "snapshots":
        return client
          .call<SnapshotListResult>(CloudOps.snapshotList, { machine })
          .then((result): CloudSnapshot[] => result.snapshots);
      case "ports":
        return client
          .call<PortListResult>(CloudOps.portList, { machine })
          .then((result): PortForward[] => result.forwards);
    }
  }
}
