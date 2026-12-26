#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
import { Bridge } from "./bridge.ts";
import { backendEnv, optionsFromEnv, sharedBrowserFromEnv } from "./config.ts";
import { RpcPeer } from "./rpc.ts";

// The harness process cmux starts: ACP on stdio, Cloud v2 behind it. See bridge.ts.
// Given a verb (`term --thread ID`, `move`, ...), it is the CLI instead (cli.ts): compiled into one
// executable, the chat's terminal button runs this same file.

const verb = process.argv[2];
if (verb && !verb.startsWith("-")) {
  await (await import("./cli.ts")).main(process.argv.slice(2));
  // `term` keeps running on its sockets and `browser-proxy` on its port; every other verb is done here.
  if (verb !== "term" && verb !== "browser-proxy") process.exit(process.exitCode ?? 0);
  await new Promise(() => {});
}

const debug = process.env.CMUX_CLOUD_V2_DEBUG;
const log = debug ? (line: string) => appendFileSync(debug, `${new Date().toISOString()} ${line}\n`) : undefined;
const peer = new RpcPeer((line) => {
  // Keep method-level diagnostics, never the response, tool payload or streamed reply.
  if (log) {
    const message = JSON.parse(line) as { method?: string; error?: unknown };
    log(`-> ${message.method ?? (message.error ? "error" : "result")}`);
  }
  process.stdout.write(line);
});
// A build whose environment names no backend takes the one its account is on (config.ts `backendEnv`).
const env = await backendEnv();
// The Cloud browser's proxy outlives this process (browser-shared.ts): the daemon ends an idle chat's bridge.
new Bridge(peer, { ...optionsFromEnv(env), sharedBrowser: sharedBrowserFromEnv(env), log });

const decoder = new TextDecoder();
const reader = Bun.stdin.stream().getReader();
for (;;) {
  const { value, done } = await reader.read();
  if (done) break;
  peer.feed(decoder.decode(value, { stream: true }));
}
peer.closed();
process.exit(0);
