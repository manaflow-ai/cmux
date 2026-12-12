// The driver conformance suite, on every driver:
//   bun test server/control/src/drivers                    # local driver + provider driver over the fake API
//   CLOUD_TS_REAL_VM_TESTS=1 FREESTYLE_ENV_FILE=… CLOUD_TS_VM_IMAGE=sh-… \
//   CLOUD_TS_TEST_PORT=4791 CLOUD_TS_PUBLIC_WS=wss://<public host>/v1/machine bun test server/control/src/drivers
// The real run makes two small VMs and one snapshot, each with a 30 min deletion deadline, and
// deletes them when it ends. CLOUD_TS_PUBLIC_WS must reach 127.0.0.1:CLOUD_TS_TEST_PORT.

import { rmSync } from "node:fs";
import { driverConformance } from "./conformance.ts";
import { apiKeyFromEnv, FreestyleDriver } from "./freestyle.ts";
import { LocalDriver } from "./local.ts";
import { FakeFreestyle } from "./testing/fake-freestyle.ts";

const tmp = (what: string) => `/tmp/cloud-ts-${what}-${process.pid}-${Math.random().toString(16).slice(2, 8)}`;

driverConformance({
  name: "local processes",
  async make() {
    const root = tmp("conf-local");
    return { driver: new LocalDriver(root), cleanup: () => rmSync(root, { recursive: true, force: true }) };
  },
});

driverConformance({
  name: "provider driver over a fake of the provider API",
  async make() {
    const fake = new FakeFreestyle(tmp("conf-fake"));
    const driver = new FreestyleDriver({ api: { apiKey: fake.apiKey, baseUrl: fake.baseUrl }, image: fake.image });
    return { driver, cleanup: () => fake.stop() };
  },
});

if (process.env.CLOUD_TS_REAL_VM_TESTS) {
  const image = process.env.CLOUD_TS_VM_IMAGE;
  const publicWs = process.env.CLOUD_TS_PUBLIC_WS;
  const port = Number(process.env.CLOUD_TS_TEST_PORT);
  if (!image || !publicWs || !port) throw new Error("real VM tests need CLOUD_TS_VM_IMAGE, CLOUD_TS_PUBLIC_WS and CLOUD_TS_TEST_PORT");
  driverConformance({
    name: "provider driver on real VMs",
    stepMs: 90_000,
    pauseMs: 3000,
    async make() {
      const driver = new FreestyleDriver({ api: { apiKey: apiKeyFromEnv() }, image, slugPrefix: "cts2-conf-", ttlSeconds: 1800, snapshotTtlSeconds: 1800 });
      return { driver, port, publicWs };
    },
  });
}
