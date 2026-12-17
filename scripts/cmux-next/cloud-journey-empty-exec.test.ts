import { describe, expect, test } from "bun:test";
import { type ExecResult, execAnswerDetail, execNonEmpty } from "./cloud-journey";

// Production runs 46585654187 ("break glass: keep warm ... outcomes none: ") and 46535934598 ("GitHub on the machine
// (stub) ... exit 1 ") failed on an exec that answered nothing while the same steps passed on the runs around them.
describe("a journey-only step asks an empty exec once more and says why", () => {
  const answers = (...rs: ExecResult[]) => {
    const asked: string[] = [];
    const exec = async (command: string) => {
      asked.push(command);
      return rs.shift() ?? { code: 0, stdout: "", stderr: "" };
    };
    return { exec, asked };
  };
  const noPause = async () => {};

  test("an answer with output is taken at once, pass or fail", async () => {
    const { exec, asked } = answers({ code: 3, stdout: '{"outcome":"refused"}', stderr: "" });
    const r = await execNonEmpty(exec, "keep-warm", undefined, noPause);
    expect([r.code, asked.length, r.retried]).toEqual([3, 1, undefined]);
  });

  test("an empty failure is asked again; the second answer and the first's cause are kept", async () => {
    const { exec, asked } = answers(
      { code: 1, stdout: "", stderr: "cmux: carrier dial: relay closed\n" },
      { code: 0, stdout: '{"outcome":"kept"}\n{"outcome":"ended"}', stderr: "" },
    );
    const r = await execNonEmpty(exec, "keep-warm", undefined, noPause);
    expect(asked).toEqual(["keep-warm", "keep-warm"]);
    expect(r.stdout).toContain("kept");
    expect(r.retried).toBe("first try exit 1, nothing on stdout: cmux: carrier dial: relay closed");
  });

  test("an empty failure twice names the exit and stderr, never an empty detail", async () => {
    const { exec } = answers({ code: 1, stdout: "", stderr: "" }, { code: 1, stdout: " \n", stderr: "cmux: machine.unavailable" });
    const r = await execNonEmpty(exec, "github", undefined, noPause);
    expect(execAnswerDetail(r)).toBe("exit 1, nothing on stdout; stderr: cmux: machine.unavailable (asked twice; first try exit 1, nothing on stdout)");
  });
});
