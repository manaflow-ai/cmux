/// The account gateway's wire names, in one place: values acpmux and the team's account gateway
/// send or persist (a route kind in `_acpmux/route/list`). They change only together with acpmux.

/// The route kind acpmux reports for the account gateway (routes.rs). The Account menu lists no
/// such route as an account: the gateway is a transport, not a sign-in.
export const GATEWAY_ROUTE_KIND = "subrouter";
