/** The newest daemon protocol this page speaks (cmux-daemon-conn-core `PROTOCOL_VERSION`). */
export const SUPPORTED_PROTOCOL = 12;
/** The oldest daemon protocol this page still connects to (cmux-daemon-conn-core `PROTOCOL_MIN`).
 *  Any protocol from here up connects; features gate on capability names, never on the number
 *  (RFD 0246 rule 2). Raising it is its own PR. */
export const PROTOCOL_MIN = 12;

/** The page's verdict on a daemon's `identify`, the same window as the app's `protocol_verdict`. */
export type ProtocolVerdict =
  | { kind: "accept" }
  /** The daemon is older than `PROTOCOL_MIN`: update the daemon. */
  | { kind: "daemon_too_old"; have: number; need: number }
  /** The daemon no longer speaks this page's protocol (its `min_protocol` is past ours): update the page. */
  | { kind: "page_too_old"; have: number; need: number };

export function protocolVerdict(protocol: number, minProtocol?: number): ProtocolVerdict {
  if (!Number.isInteger(protocol) || protocol < PROTOCOL_MIN) {
    return { kind: "daemon_too_old", have: protocol, need: PROTOCOL_MIN };
  }
  if (minProtocol !== undefined && minProtocol > SUPPORTED_PROTOCOL) {
    return { kind: "page_too_old", have: SUPPORTED_PROTOCOL, need: minProtocol };
  }
  return { kind: "accept" };
}

export function supportsProtocol(protocol: number, minProtocol?: number): boolean {
  return protocolVerdict(protocol, minProtocol).kind === "accept";
}
