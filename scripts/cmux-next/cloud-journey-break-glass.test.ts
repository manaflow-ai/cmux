import { describe, expect, test } from "bun:test";
import { verbNotOnImage } from "./cloud-journey";

// Gateway E2E runs 46354034888 and 46357175759 went red on "break glass: keep warm": the guest image's cmux predates
// `machine keep-warm` (#68546) and answers usage.invalid, which the step's old skip pattern did not know.
const PRE_VERB = `{"code":"usage.invalid","details":{},"message":"unknown or incomplete machine action; run \`cmux machine --help\` for its actions","retryable":false}`;

describe("break-glass steps skip a verb the image's cmux does not have", () => {
  test("usage.invalid from a cmux before the verb skips, for both verbs", () => {
    expect(verbNotOnImage("keep-warm", PRE_VERB, [])).toBe(true);
    expect(verbNotOnImage("request", PRE_VERB, [])).toBe(true);
  });

  test("the older usage and subcommand answers still skip", () => {
    expect(verbNotOnImage("keep-warm", "usage: cmux machine keep-warm --hours N", [])).toBe(true);
    expect(verbNotOnImage("request", "error: unrecognized subcommand 'request'", [])).toBe(true);
  });

  test("a real refusal is not a skip", () => {
    const unreachable = `{"code":"machine.unreachable","details":{},"message":"Check this machine's connection and retry the machine request.","retryable":false}`;
    expect(verbNotOnImage("request", unreachable, [])).toBe(false);
    expect(verbNotOnImage("keep-warm", unreachable, [])).toBe(false);
  });

  test("an answer with an outcome is never a skip", () => {
    expect(verbNotOnImage("keep-warm", PRE_VERB, ["kept"])).toBe(false);
  });
});
