import { describe, expect, test } from "bun:test";
import { callDescription, inputDiffs, mergeToolItem, shellCommand } from "../src/agent-session/acpmux/direct/toolItems";
import { canonicalCall } from "../src/agent-session/acpmux/toolNames";
import { editedPaths, toolLabel } from "../src/agent-session/acpmux/toolPaths";

describe("Antigravity tool call rendering", () => {
  test("extracts CommandLine and toolSummary from run_command rawInput", () => {
    const rawInput = { CommandLine: "cat b.txt", WaitMsBeforeAsync: 5000, toolSummary: "Read b.txt with cat" };
    expect(shellCommand(rawInput)).toBe("cat b.txt");
    expect(callDescription(rawInput)).toBe("Read b.txt with cat");

    const item = mergeToolItem(
      undefined,
      {
        name: "run_command",
        title: "cat b.txt",
        kind: "execute",
        status: "completed",
        rawInput,
      },
      "call_1",
      "hello\n",
      1000,
    );
    expect(item.tool?.name).toBe("run_command");
    expect(item.tool?.command).toBe("cat b.txt");
    expect(item.tool?.description).toBe("Read b.txt with cat");
    expect(canonicalCall(item.tool!)?.tool).toBe("shell");
    expect(toolLabel(item.tool!, "Tool", (c) => c, "/proj")).toBe("Read b.txt with cat");
    expect(toolLabel(item.tool!, "Tool", (c) => c, "/proj", undefined, false)).toBe("cat b.txt");
  });

  test("renders Antigravity read_file, edit_file, and write_file with canonical verbs and PascalCase Path", () => {
    const read = mergeToolItem(
      undefined,
      {
        name: "read_file",
        title: "File a.txt",
        kind: "read",
        status: "completed",
        rawInput: { Path: "/proj/a.txt" },
      },
      "call_2",
      "line1\n",
      1000,
    ).tool!;
    expect(canonicalCall(read)).toEqual({ tool: "read", input: { path: "/proj/a.txt" } });
    expect(toolLabel(read, "Tool", (c) => c, "/proj")).toBe("Read a.txt");

    const edit = mergeToolItem(
      undefined,
      {
        name: "edit_file",
        title: "File a.txt",
        kind: "edit",
        status: "in_progress",
        rawInput: { Path: "/proj/a.txt", Target: "line2", Replacement: "line2_edited" },
      },
      "call_3",
      "",
      1000,
    ).tool!;
    expect(canonicalCall(edit)).toEqual({ tool: "edit", input: { path: "/proj/a.txt" } });
    expect(editedPaths(edit)).toEqual(["/proj/a.txt"]);
    expect(toolLabel(edit, "Tool", (c) => c, "/proj")).toBe("Edit a.txt");
    expect(inputDiffs(JSON.parse(edit.inputSummary!))).toEqual([
      { path: "/proj/a.txt", oldText: "line2", newText: "line2_edited", fragment: true, fromInput: true },
    ]);

    const write = mergeToolItem(
      undefined,
      {
        name: "write_file",
        title: "File b.txt",
        kind: "edit",
        status: "completed",
        rawInput: { Path: "/proj/b.txt", Content: "hello", Overwrite: true },
      },
      "call_4",
      "",
      1000,
    ).tool!;
    expect(canonicalCall(write)).toEqual({ tool: "write", input: { path: "/proj/b.txt" } });
    expect(editedPaths(write)).toEqual(["/proj/b.txt"]);
    expect(toolLabel(write, "Tool", (c) => c, "/proj")).toBe("Write b.txt");
  });
});
