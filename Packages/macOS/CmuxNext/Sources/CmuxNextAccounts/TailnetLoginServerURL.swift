import Foundation

/// The login-server endpoint accepted by `cmux vm tailnet join|connect`.
///
/// Headscale deployments commonly use a plain HTTP endpoint during local or
/// development setup. The caller must opt into that case with `allowHTTP`.
/// Credentials and fragments do not belong in a control-server URL and are
/// rejected before the bundled CLI is launched.
enum TailnetLoginServerURL: Equatable {
    enum Validation: Equatable {
        case omitted
        case valid(String)
        case invalid
    }

    static func validate(_ rawValue: String?, allowHTTP: Bool) -> Validation {
        guard let rawValue else { return .omitted }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return .omitted }
        guard !value.contains(where: { $0.isWhitespace }),
              var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || (allowHTTP && scheme == "http"),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil else {
            return .invalid
        }

        // URLComponents preserves the endpoint's path, port, and query while
        // making the scheme's case deterministic for the CLI and tests.
        components.scheme = scheme
        guard let normalized = components.string, !normalized.isEmpty else { return .invalid }
        return .valid(normalized)
    }
}
