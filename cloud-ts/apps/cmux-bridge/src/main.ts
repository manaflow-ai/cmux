#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
import { Bridge } from "./bridge.ts";
import { optionsFromEnv } from "./config.ts";
import { RpcPeer } from "./rpc.ts";

// The harness process cmux starts: ACP on stdio, Cloud v2 behind it. See bridge.ts.

const debug = process.env.CMUX_CLOUD_V2_DEBUG;
const log = debug ? (line: string) => appendFileSync(debug, `${new Date().toISOString()} ${line}\n`) : undefined;
const peer = new RpcPeer((line) => {
  log?.(`-> ${line.slice(0, 2000).trimEnd()}`);
  process.stdout.write(line);
});
new Bridge(peer, { ...optionsFromEnv(), log });

const decoder = new TextDecoder();
const reader = Bun.stdin.stream().getReader();
for (;;) {
  const { value, done } = await reader.read();
  if (done) break;
  peer.feed(decoder.decode(value, { stream: true }));
}
peer.closed();
process.exit(0);
