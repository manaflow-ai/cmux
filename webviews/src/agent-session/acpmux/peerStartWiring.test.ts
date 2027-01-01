import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

// The bug this guards (a new chat picked for another machine ran on this Mac): the composer started the
// chat on the machine and dropped its answer (`.catch(() => undefined)`), then prefilled a folder the
// machine refuses. Each pick of another machine now goes through App.tsx `startOnMachine`, which shows the
// refusal and holds Send (peerStartRefusal.ts); a machine pick prefills only a known checkout
// (peerStartFolder.ts). These read the source: the composer's own tests need the whole pane mounted.
const read = (name: string) => readFileSync(new URL(name, import.meta.url), "utf8");

const droppedPeerStart = /callNative\("chat\.new",[^;]*\bpeer\b[^;]*\)\s*\.catch\(\(\) => undefined\)/g;

test("no pick of another machine drops the machine's refusal", () => {
  for (const file of ["./App.tsx", "./pane/PaneComposer.tsx"]) {
    expect({ file, dropped: [...read(file).matchAll(droppedPeerStart)].map((match) => match[0]) }).toEqual({
      file,
      dropped: [],
    });
  }
});

test("a start another machine refused is shown and holds Send", () => {
  const app = read("./App.tsx");
  expect(app).toMatch(/const blockSend =[^;]*Boolean\(peerRefusal\)/);
  expect(app).toMatch(/setPeerRefusal\(refusal\);\s*notices\.failed\(refusal\.text\);/);
});

test("a machine pick prefills only a folder known to be a checkout there", () => {
  const composer = read("./ComposerContext.tsx");
  expect(composer).toContain("machineStartFolder(");
  expect(composer).not.toContain("availableFolders(summary, sessions, id)[0]");
});
