// Types for stand-in-stack-token.mjs (plain JavaScript so cancelled.mjs can import it under Node).
import type { CryptoKey, JWK, KeyObject } from "jose"

export declare const STAND_IN_PROJECT: string
export declare const newStandInKey: () => Promise<{ privateKey: CryptoKey | KeyObject; publicJwk: JWK }>
export declare const importStandInKey: (jwk: JWK) => Promise<CryptoKey | KeyObject | Uint8Array>
export declare const standInToken: (privateKey: CryptoKey | KeyObject | Uint8Array, sub: string, project?: string) => Promise<string>
