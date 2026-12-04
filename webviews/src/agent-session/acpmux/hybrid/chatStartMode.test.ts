// Hybrid's gate (hybrid/chatStartMode.ts): a This Mac chat cannot move to Cloud, a Hybrid or Auto one can, and a chat
// nothing recorded moves as before.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { translate } from "../i18n";
import { chatStartMode, rememberChatStart, withHybridGate, type StartModeStore } from "./chatStartMode";

function memory(): StartModeStore {
  const values = new Map<string, string>();
  return { getItem: (name) => values.get(name) ?? null, setItem: (name, value) => void values.set(name, value) };
}

test("a chat's start is recorded and read back; the newest record wins", () => {
  const store = memory();
  expect(chatStartMode("a", store)).toBeUndefined();
  rememberChatStart("a", "local", store);
  rememberChatStart("b", "hybrid", store);
  expect(chatStartMode("a", store)).toBe("local");
  expect(chatStartMode("b", store)).toBe("hybrid");
  rememberChatStart("a", "hybrid", store);
  expect(chatStartMode("a", store)).toBe("hybrid");
});

test("only the newest few hundred records are kept", () => {
  const store = memory();
  for (let i = 0; i < 450; i += 1) rememberChatStart(`s${i}`, "local", store);
  expect(chatStartMode("s0", store)).toBeUndefined();
  expect(chatStartMode("s449", store)).toBe("local");
});

test("a value written by hand or another build reads as nothing recorded", () => {
  const store = memory();
  store.setItem("cmux.agentPane.chatStartModes", "{not json");
  expect(chatStartMode("a", store)).toBeUndefined();
  store.setItem(
    "cmux.agentPane.chatStartModes",
    JSON.stringify([
      ["a", "sideways"],
      ["b", "auto"],
    ]),
  );
  expect(chatStartMode("a", store)).toBeUndefined();
  expect(chatStartMode("b", store)).toBe("auto");
});

test("Move to Cloud says Hybrid chats only on a This Mac chat, and nothing new on any other", () => {
  const hybridOnly = translate("machineChip.hybridOnly");
  const t = (key: Parameters<typeof translate>[0]) => translate(key);
  expect(withHybridGate({}, "local", t)).toEqual({ move: hybridOnly });
  expect(withHybridGate({}, "hybrid", t)).toEqual({});
  expect(withHybridGate({}, "auto", t)).toEqual({});
  expect(withHybridGate({}, undefined, t)).toEqual({});
  // The app's own reason stays: it says what to do first.
  expect(withHybridGate({ move: "Sign in first" }, "local", t)).toEqual({ move: "Sign in first" });
  // Bring Back is never Hybrid's to close.
  expect(withHybridGate({ bringBack: "No folder" }, "local", t)).toEqual({ bringBack: "No folder", move: hybridOnly });
});

test("every machine menu reads the gate: the composer's, Session Info's row and its native menu", () => {
  const read = (path: string) => readFileSync(new URL(path, import.meta.url), "utf8");
  expect(read("../App.tsx")).toMatch(/withHybridGate\(offloadReasonsOf\(offloads, moveReasons\), startMode, t\)/);
  expect(read("../machine/MachineRowMenu.tsx")).toMatch(/withHybridGate\(offloadReasonsOf\(/);
  expect(read("../session-info/native/NativeSessionInfo.tsx")).toMatch(/withHybridGate\(offloadReasonsOf\(/);
});
