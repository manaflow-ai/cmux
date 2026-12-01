/**
 * Lightweight no-op auth stub for embedded cmux agent-engine.
 * Direct local/LAN/Tailscale/SSH pairing works with zero cloud auth SDK dependency.
 */
export interface StubAuthState {
  readonly isLoaded: boolean;
  readonly isSignedIn: boolean;
  readonly userId: string | null;
  readonly sessionId: string | null;
  readonly getToken: (options?: unknown) => Promise<string | null>;
}

export interface StubClerkInstance {
  readonly status: string;
  readonly session: {
    readonly getToken: (options?: unknown) => Promise<string | null>;
  } | null;
  readonly openSignIn: (props?: unknown) => void;
  readonly openUserProfile: (props?: unknown) => void;
  readonly signOut: (props?: unknown) => Promise<void>;
}

const NOOP_AUTH_STATE: StubAuthState = {
  isLoaded: true,
  isSignedIn: false,
  userId: null,
  sessionId: null,
  getToken: async () => null,
};

const NOOP_CLERK_INSTANCE: StubClerkInstance = {
  status: "ready",
  session: null,
  openSignIn: () => {},
  openUserProfile: () => {},
  signOut: async () => {},
};

export function useAuth(_options?: { readonly treatPendingAsSignedOut?: boolean }): StubAuthState {
  return NOOP_AUTH_STATE;
}

export function useClerk(): StubClerkInstance {
  return NOOP_CLERK_INSTANCE;
}
