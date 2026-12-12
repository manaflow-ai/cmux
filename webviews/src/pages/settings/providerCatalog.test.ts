import { canAddProvider, cloudProviderForFamily, providerById, listedInConnectPicker } from "./providerCatalog";
import { expect, test } from "bun:test";
import { providerCatalog, providerGroupName, providerGroups, searchProviders } from "./providerCatalog";

test("the catalog has distinct providers and at least one entry in each group", () => {
  expect(new Set(providerCatalog.map(({ id }) => id)).size).toBe(providerCatalog.length);
  for (const group of providerGroups) expect(providerCatalog.some((provider) => provider.group === group)).toBe(true);
});

test("provider links use HTTPS except for local loopback endpoints", () => {
  for (const provider of providerCatalog) {
    for (const value of [provider.baseUrl, provider.keyUrl, provider.docsUrl]) {
      if (!value) continue;
      const url = new URL(value);
      expect(url.username).toBe("");
      expect(url.password).toBe("");
      if (provider.group === "local" && value === provider.baseUrl && url.protocol === "http:") {
        expect(url.hostname).toBe("localhost");
      } else {
        expect(url.protocol).toBe("https:");
      }
    }
  }
});

test("the Settings browser admits exactly the catalog's key pages", async () => {
  const catalogUrls = new Set(
    providerCatalog.flatMap(({ keyUrl, regions }) => [
      ...(keyUrl ? [keyUrl] : []),
      ...(regions?.map((region) => region.keyUrl) ?? []),
    ]),
  );
  const policyFile = new URL(
    "../../../../Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/SettingsModelKeyPages.swift",
    import.meta.url,
  );
  const swift = await Bun.file(policyFile).text();
  const nativeUrls = new Set(Array.from(swift.matchAll(/"(https:\/\/[^"]+)"/g), ([, url]) => url));
  expect([...nativeUrls].sort()).toEqual([...catalogUrls].sort());
});

test("search finds providers by name, group and host", () => {
  expect(searchProviders("API.DEEPSEEK.COM").map(({ id }) => id)).toEqual(["deepseek"]);
  expect(searchProviders("moonshot kimi").map(({ id }) => id)).toEqual(["kimi-code", "moonshot"]);
  expect(searchProviders(providerGroupName("codingPlans"))).toEqual(
    providerCatalog.filter((provider) => provider.group === "codingPlans"),
  );
  expect(searchProviders("localhost").map(({ id }) => id)).toEqual(["ollama", "lm-studio"]);
});

test("subscription families resolve to their Cloud provider", () => {
  expect(cloudProviderForFamily("codex")).toBe("chatgpt");
  expect(cloudProviderForFamily("claude")).toBe("claude");
  expect(cloudProviderForFamily("grok")).toBe("xai");
  expect(cloudProviderForFamily("supergrok")).toBe("xai");
  expect(cloudProviderForFamily("x-ai")).toBe("xai");
  expect(cloudProviderForFamily("github-copilot")).toBeUndefined();
  // Capy.ai's providers launch in Cloud (#69330): Kimi Code is its own Cloud provider.
  expect(cloudProviderForFamily("kimi-code")).toBe("kimi-code");
  expect(cloudProviderForFamily("cursor")).toBeUndefined();
  expect(cloudProviderForFamily("cursor-agent")).toBeUndefined();
});

test("Cloud Connect only offers launchable keys and plans", () => {
  const offers = (id: string, cloud: boolean) => canAddProvider(providerById(id)!, cloud);
  // Capy.ai's model providers launch in Cloud too (#69330); a custom endpoint and a local server stay on this Mac.
  for (const id of ["endpoint", "ollama"]) {
    expect(offers(id, false)).toBe(true);
    expect(offers(id, true)).toBe(false);
  }
  for (const id of [
    "chatgpt",
    "claude",
    "anthropic",
    "openai",
    "google",
    "vertex-express",
    "xai",
    "grok",
    "copilot",
    "kimi-code",
    "deepseek",
    "moonshot",
    "opencode-go",
    "openrouter",
    "bedrock",
  ]) {
    expect(offers(id, true)).toBe(true);
  }
});
test("Qwen uses the international endpoint", () => {
  expect(providerById("qwen")?.baseUrl).toBe("https://dashscope-intl.aliyuncs.com/compatible-mode/v1");
});

test("the Connect picker lists Antigravity for Google's models, not Gemini, and Gemini stays in the catalog", () => {
  const listed = (id: string) => listedInConnectPicker(providerById(id)!);
  expect(listed("antigravity")).toBe(true);
  expect(listed("gemini")).toBe(false);
  // The Gemini API key and Vertex are keys, not the Gemini plan: they stay.
  expect(listed("google")).toBe(true);
  expect(listed("vertex-express")).toBe(true);
  // A link that names Gemini still opens its form, and a saved Gemini connection keeps its row.
  expect(canAddProvider(providerById("gemini")!, false)).toBe(true);
  expect(cloudProviderForFamily("gemini")).toBe("gemini");
  // A search for Google finds Antigravity among the listed plans.
  const plans = searchProviders("google")
    .filter((provider) => provider.group === "subscriptions" && canAddProvider(provider, false))
    .filter(listedInConnectPicker)
    .map(({ id }) => id);
  expect(plans).toEqual(["antigravity"]);
});
