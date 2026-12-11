public import Foundation
public import Sentry

/// One breadcrumb as the app describes it: a fixed category, a one-line message and string data.
public struct MobileBreadcrumb: Sendable, Equatable {
    /// How serious the step was.
    public enum Level: Sendable, Equatable {
        case info
        case warning
        case error
    }

    public var level: Level
    public var message: String
    public var data: [String: String]
    public var timestamp: Date

    /// - Parameters:
    ///   - level: How serious the step was.
    ///   - message: One line of fixed words.
    ///   - data: Fixed-vocabulary key-value pairs.
    ///   - timestamp: When the step happened.
    public init(level: Level, message: String, data: [String: String] = [:], timestamp: Date = Date()) {
        self.level = level
        self.message = message
        self.data = data
        self.timestamp = timestamp
    }
}

/// The Sentry SDK as the iPhone app drives it, behind a protocol so a test never starts Sentry.
public protocol MobileSentryRuntime: Sendable {
    /// Whether the SDK is running now.
    var isRunning: Bool { get }
    /// Starts the SDK with `options` and tags it `cmux.config` and `cmux.audience`.
    func start(_ options: MobileSentryOptions, tags: [String: String])
    /// Stops the SDK: no event, session or breadcrumb leaves the phone after this.
    func stop()
    /// Adds a breadcrumb to the trail the next event carries.
    func addBreadcrumb(_ breadcrumb: MobileBreadcrumb)
    /// Sets a tag on every later event.
    func setTag(_ value: String, for key: String)
    /// Forgets every breadcrumb recorded so far.
    func clearBreadcrumbs()
}

/// The real SDK.
public struct LiveMobileSentryRuntime: MobileSentryRuntime {
    public init() {}

    public var isRunning: Bool { SentrySDK.isEnabled }

    public func start(_ options: MobileSentryOptions, tags: [String: String]) {
        let sdkOptions = options.makeOptions()
        sdkOptions.initialScope = { scope in
            for (key, value) in tags { scope.setTag(value: value, key: key) }
            return scope
        }
        SentrySDK.start(options: sdkOptions)
    }

    public func stop() {
        SentrySDK.close()
    }

    public func addBreadcrumb(_ breadcrumb: MobileBreadcrumb) {
        guard SentrySDK.isEnabled else { return }
        let crumb = Breadcrumb(level: breadcrumb.level.sentryLevel, category: MobileSentryEventGate.breadcrumbCategory)
        crumb.message = breadcrumb.message
        crumb.timestamp = breadcrumb.timestamp
        if !breadcrumb.data.isEmpty { crumb.data = breadcrumb.data }
        SentrySDK.addBreadcrumb(crumb)
    }

    public func setTag(_ value: String, for key: String) {
        guard SentrySDK.isEnabled else { return }
        SentrySDK.configureScope { scope in scope.setTag(value: value, key: key) }
    }

    public func clearBreadcrumbs() {
        guard SentrySDK.isEnabled else { return }
        SentrySDK.configureScope { scope in scope.clearBreadcrumbs() }
    }
}

extension MobileBreadcrumb.Level {
    fileprivate var sentryLevel: SentryLevel {
        switch self {
        case .info: .info
        case .warning: .warning
        case .error: .error
        }
    }
}
