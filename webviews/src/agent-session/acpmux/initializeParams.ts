// The page's `initialize` params, apart from direct.ts so the page's first classic script
// (chatSnapshot/earlyOpen.ts) asks the same handshake without loading the client. Imports nothing.

/// RFC 1950 (frame_compress.rs); DecompressionStream's "deflate".
export const FRAME_CODEC = "zlib";

/// `initialize` params; `schemas/agent-pane/initialize-params.json` ties them to the relay's
/// `knownParams` (AcpmuxPaneMethods+Params.swift); an unknown key refuses all connections.
/// `compression`: only the page's remote socket (`frameCompression`); the bridge's relay refuses it.
export function initializeParams(options: { compression?: boolean } = {}) {
  const acpmux: {
    peerRowBatches: true;
    chunkDeltas: true;
    sessionChangedDelta: true;
    compression?: string[];
  } = {
    peerRowBatches: true,
    chunkDeltas: true,
    sessionChangedDelta: true,
  };
  if (options.compression) acpmux.compression = [FRAME_CODEC];
  return {
    protocolVersion: 1,
    clientInfo: { name: "cmux-react-agent-pane", version: "1" },
    clientCapabilities: {},
    // Older acpmux ignores each key. Peer list: `_acpmux/peer_rows_changed`
    // (`SessionPager.peerRowsChanged`). `chunkDeltas`/`sessionChangedDelta`: later ones as
    // `_acpmux/chunk`/`_acpmux/session_patch`, expanded by `receive` (chatDeltas.ts).
    // `compression`: messages >= 16 KiB as a zlib Binary frame (frame_compress.rs).
    _meta: { acpmux },
  };
}
