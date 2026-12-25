/**
 * Lifetime of the session minted for the native app at sign-in.
 *
 * Stack fixes a session's expiry when it is created and a token refresh never
 * extends it, so this is how often every Mac is signed out however much it is
 * used; an iPhone then cannot reach that Mac until someone signs in on it. One
 * year is Stack's own default, which the iPhone app's sign-in already gets.
 */
export const NATIVE_SESSION_EXPIRES_IN_MILLIS = 365 * 24 * 60 * 60 * 1000;
