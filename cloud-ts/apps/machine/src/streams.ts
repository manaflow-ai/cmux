// The machine's end of stream channels (see packages/protocol/src/ext/bin.ts), shared by the
// extensions that move bytes. One instance per namespace.

import { StreamEnd, streamParse } from "../../../packages/protocol/src/ext/index.ts";
import type { MachineApi } from "./ext/types.ts";

export class MachineStreams {
  private open_ = new Map<number, { end: StreamEnd; onClose: () => void }>();
  constructor(readonly ns: string) {}

  /** Start the machine's end of `chan`. `onClose` runs when the other side closes it (or at shutdown). */
  open(api: MachineApi, chan: number, onClose: () => void): StreamEnd {
    this.open_.get(chan)?.onClose();
    const end = new StreamEnd(chan, (p) => api.sendBin(this.ns, p));
    this.open_.set(chan, { end, onClose });
    return end;
  }

  has(chan: number) {
    return this.open_.has(chan);
  }

  /** A binary frame for this namespace. */
  feed(payload: Uint8Array) {
    const f = streamParse(payload);
    if (f) this.open_.get(f.chan)?.end.feed(f);
  }

  /** The other side sent `close { chan }`. */
  closed(chan: number) {
    const s = this.open_.get(chan);
    if (!s) return;
    this.open_.delete(chan);
    s.end.close();
    s.onClose();
  }

  /** The machine ends the channel, with a result or an error for the other side. */
  finish(api: MachineApi, chan: number, body: Record<string, unknown> = {}) {
    const s = this.open_.get(chan);
    if (!s) return;
    this.open_.delete(chan);
    s.end.close();
    api.send({ op: "ext", ns: this.ns, type: "close", body: { ...body, chan } });
  }

  closeAll() {
    for (const chan of [...this.open_.keys()]) this.closed(chan);
  }
}
