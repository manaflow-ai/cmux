# Provider account routing

The iOS composer now mirrors the Mac chat account flow for paired chats.

- `_acpmux/route/list` populates an Account submenu with custom routes and the provider's built-in CLI login.
- The active route is checked, including the built-in default when no custom route is bound.
- Selecting a custom route calls `_acpmux/chat/route.set` with `when: "after-turn"`.
- Selecting the built-in login returns the chat to its configured default route with `routeId: null`.
- Disabled or signed-out routes remain visible and disabled so an unavailable account is explained rather than silently selected.

The route metadata fixtures are synthetic and contain no credentials. Regression coverage is in
`CmuxMobileLiveTests/AccountRoutingLiveTests.swift`.
