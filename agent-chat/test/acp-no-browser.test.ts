import { expect, test } from "bun:test";
import { acpSpawnEnv } from "../adapters/acp";

test("acpSpawnEnv always suppresses unsolicited browser OAuth launches", () => {
  const env = acpSpawnEnv({ PATH: "/usr/bin", NO_BROWSER: "", NO_OPEN_BROWSER: "0" });
  expect(env.PATH).toBe("/usr/bin");
  expect(env.NO_BROWSER).toBe("true");
  expect(env.NO_OPEN_BROWSER).toBe("1");
  expect(env.CODEROUTER_NO_BROWSER).toBe("1");
});
