import type { ProviderCallInput, ProviderCatalog } from "../src/machine-providers.ts"

/**
 * A stand-in for the platform's provider surface (src/machine-providers.ts): the catalog the platform serves for
 * these provider ids, and every call it was sent, with the env values it carried. `answer` decides each call's result.
 */
export type SentCall = ProviderCallInput & { readonly env: Readonly<Record<string, string>> }
type Answer = (call: SentCall) => { ok: true; value: unknown } | { ok: false; error: { code: string; message: string; final: boolean } }

export const fakeCatalog = (): ProviderCatalog => ({
  version: 1,
  hands: [
    { id: "freestyle", keyVar: "HAND_FREESTYLE_API_KEY", readyWhen: ["HAND_FREESTYLE_API_KEY", "HAND_SANDBOX_SNAPSHOT"], manageWhen: ["HAND_FREESTYLE_API_KEY"], probe: true, stub: false },
    { id: "e2b", keyVar: "HAND_E2B_API_KEY", readyWhen: ["HAND_E2B_API_KEY"], manageWhen: ["HAND_E2B_API_KEY"], probe: true, stub: false },
    { id: "daytona", keyVar: "HAND_DAYTONA_API_KEY", readyWhen: ["HAND_DAYTONA_API_KEY"], manageWhen: ["HAND_DAYTONA_API_KEY"], probe: true, stub: false },
    { id: "modal", keyVar: "HAND_MODAL_TOKEN", readyWhen: ["HAND_MODAL_TOKEN"], manageWhen: ["HAND_MODAL_TOKEN"], probe: false, stub: true }
  ],
  legacyHand: "freestyle",
  teamVm: { id: "freestyle", keyWhen: ["FREESTYLE_API_KEY"] },
  secrets: ["FREESTYLE_API_KEY", "HAND_DAYTONA_API_KEY", "HAND_E2B_API_KEY", "HAND_FREESTYLE_API_KEY", "HAND_SANDBOX_SNAPSHOT", "HAND_VM_API_KEY", "TEAM_VM_API_KEY"],
  aliases: { HAND_FREESTYLE_API_KEY: "HAND_VM_API_KEY", FREESTYLE_API_KEY: "TEAM_VM_API_KEY" }
})

export const fakeProviderPlatform = (answer: Answer = () => ({ ok: true, value: null })) => {
  const calls: Array<SentCall> = []
  const platform = {
    providerCatalog: async () => fakeCatalog(),
    providerCall: async (input: SentCall) => {
      calls.push(input)
      return answer(input)
    }
  }
  return { calls, platform: platform as unknown as Fetcher }
}
