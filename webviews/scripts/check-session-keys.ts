#!/usr/bin/env bun
/**
 * The agent pane's views never key on a session, harness, route or account (Leo, 2026-12-08: "are there
 * other casees where it'd reload the chat? we basically never want that").
 *
 * A chat moves to another acpmux session without the person leaving it: a harness or account pick in an
 * empty chat starts the new agent's session in place, and a send after another harness's model is picked
 * forks the conversation into a new session in the same pane. A React `key` naming the session id (or the
 * harness, route or account it runs on) threw that view away and built it again on each such move: the
 * composer's hat, the tray, the minimap, the header, Session Info. Views key on the chat instead
 * (`snapshot.chatKey`, chatLineage.ts), whose new session ids flow in as data.
 *
 * This checker reads every `key={…}` in webviews/src/agent-session and fails one whose expression names
 * the chat's session (`snapshot.sessionId`, `summary.sessionId`, `shownSessionId`, a bare `sessionId`),
 * its harness or route, unless the expression names `chatKey` too. A list's own rows (`child.sessionId`
 * in a `.map`) name their item, not the shown chat, and pass. Exemptions are exact and say why.
 *
 *   bun scripts/check-session-keys.ts
 */

import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

export type SessionKeyViolation = { file: string; line: number; key: string };

/// The shown chat's session, harness, route or account, as a key expression names them.
const SESSION_KEY =
  /(?:^|[^\w.])(?:snapshot|composerSnapshot|panelSnapshot|shown)\??\.(?:summary\??\.)?(?:sessionId|harness|routeId|account)\b|(?:^|[^\w.])summary\??\.(?:sessionId|harness)\b|\bshownSessionId\b|^\s*(?:sessionId|paneSession|autoChat)\s*$/;

/// `file|key expression` → why it may key on the session.
export const EXEMPT = new Map<string, string>([
  [
    "agent-session/acpmux/nativeTranscript/NativeTranscript.tsx|sessionId",
    "a canvas whose control went to a Worker cannot be handed out again; the native transcript is an experiment, off by default",
  ],
]);

/// Each `key={…}` in `source` with its line; the expression is read to its matching brace.
export function keyExpressions(source: string): { line: number; key: string }[] {
  const out: { line: number; key: string }[] = [];
  const pattern = /\bkey=\{/g;
  for (let match = pattern.exec(source); match; match = pattern.exec(source)) {
    let depth = 1;
    let at = match.index + match[0].length;
    const start = at;
    while (at < source.length && depth > 0) {
      const char = source[at]!;
      if (char === "{") depth += 1;
      else if (char === "}") depth -= 1;
      at += 1;
    }
    const key = source.slice(start, at - 1).trim();
    out.push({ line: source.slice(0, match.index).split("\n").length, key });
  }
  return out;
}

export function sessionKeyViolations(file: string, source: string): SessionKeyViolation[] {
  return keyExpressions(source)
    .filter(({ key }) => !key.includes("chatKey") && SESSION_KEY.test(key) && !EXEMPT.has(`${file}|${key}`))
    .map(({ line, key }) => ({ file, line, key }));
}

function* sources(dir: string): Generator<string> {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    const { name } = entry;
    if (entry.isDirectory()) yield* sources(full);
    else if (name.endsWith(".tsx") && !name.endsWith(".test.tsx") && !name.endsWith(".gallery.tsx")) yield full;
  }
}

export function findSessionKeyViolations(src = path.resolve(import.meta.dir, "../src")): SessionKeyViolation[] {
  const root = path.join(src, "agent-session");
  const out: SessionKeyViolation[] = [];
  for (const full of sources(root)) {
    const file = path.relative(src, full).split(path.sep).join("/");
    out.push(...sessionKeyViolations(file, readFileSync(full, "utf8")));
  }
  return out;
}

if (import.meta.main) {
  const violations = findSessionKeyViolations();
  for (const { file, line, key } of violations)
    console.error(`${file}:${line}: key={${key}} names the chat's session; key on snapshot.chatKey (chatLineage.ts)`);
  if (violations.length) process.exit(1);
  console.log("check-session-keys: no view keys on the chat's session");
}
