import Foundation

extension URLError.Code {
    /// Whether URLSession failed before receiving a usable Cloud response.
    /// Keep client-configuration errors (for example `badURL`) visible as
    /// service errors; only connection, DNS, and TLS failures are folded into
    /// the actionable backend-unreachable message below.
    nonisolated var isCloudBackendTransportFailure: Bool {
        switch self {
        case .cannotConnectToHost,
             .cannotFindHost,
             .timedOut,
             .networkConnectionLost,
             .notConnectedToInternet,
             .dnsLookupFailed,
             .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .serverCertificateUntrusted,
             .clientCertificateRejected,
             .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection,
             .internationalRoamingOff,
             .callIsActive,
             .dataNotAllowed:
            return true
        default:
            return false
        }
    }
}
