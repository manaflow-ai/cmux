import Foundation

/// The four states of a value that is fetched: every list in the app draws exactly these.
public enum Loadable<Value: Sendable>: Sendable {
    case idle
    case loading
    case loaded(Value)
    case failed(String)

    /// The value, once loaded.
    public var value: Value? {
        if case let .loaded(value) = self { return value }
        return nil
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    /// Maps the loaded value and keeps every other state.
    public func map<T: Sendable>(_ transform: (Value) -> T) -> Loadable<T> {
        switch self {
        case .idle: .idle
        case .loading: .loading
        case let .loaded(value): .loaded(transform(value))
        case let .failed(message): .failed(message)
        }
    }
}

extension Loadable: Equatable where Value: Equatable {}

extension Loadable {
    /// Runs `fetch` and returns its outcome as a state. Cancellation yields nil: the caller keeps what it shows.
    public static func fetching(_ fetch: @Sendable () async throws -> Value) async -> Loadable<Value>? {
        do {
            return .loaded(try await fetch())
        } catch is CancellationError {
            return nil
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
