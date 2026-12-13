public import CmuxSentryScrubbing
public import Sentry

/// The iPhone app's last stop before an event or breadcrumb leaves the phone: the shared
/// ``SentryEventScrubber`` first (paths, emails, secrets), then a deny-by-default allowlist, so a new
/// field the SDK adds is dropped until someone allows it.
///
/// What an event keeps: its level, release, dist, environment and fingerprint; the exception types, a fixed
/// vocabulary of values (Mach codes, the SDK's own app hang and watchdog sentences) and the stack frames'
/// symbols and addresses; the threads; the debug images; and the `app`, `device`, `os`, `culture` and
/// `runtime` contexts. Everything else is dropped: the message, `extra`, tags other than ``allowedTags``,
/// the user, the request, other contexts, a free-text exception value (it becomes ``withheld``), the
/// mechanism's text and data, the frames' source lines and variables, and any breadcrumb that is not one of
/// ours (``breadcrumbCategory``). The terminal, chat and file content never reaches an event: nothing in the
/// app puts it there, and nothing the SDK captures of it survives this gate.
public struct MobileSentryEventGate: Sendable {
    /// The category of every breadcrumb the app adds (the connectivity records).
    public static let breadcrumbCategory = "cmux.link"
    /// The tags the app sets: its build configuration and who the diagnostics are for.
    public static let allowedTags: Set<String> = ["cmux.config", "cmux.audience"]
    /// The contexts the SDK fills about the device and the app, none of it content.
    public static let allowedContexts: Set<String> = ["app", "device", "os", "culture", "runtime"]
    /// What replaces an exception value that is not on the allowlist.
    public static let withheld = "<withheld>"
    /// The longest breadcrumb `detail` (team records only) that is kept.
    public static let maxDetailLength = 200

    private let scrubber: SentryEventScrubber

    /// - Parameter scrubber: The shared scrubber (the Mac's), bound to the current home directory by default.
    public init(scrubber: SentryEventScrubber = SentryEventScrubber()) {
        self.scrubber = scrubber
    }

    /// Scrubs and strips `event` in place and returns it.
    public func apply(_ event: Event) -> Event {
        let event = scrubber.scrub(event)
        event.message = nil
        event.extra = nil
        event.user = nil
        event.request = nil
        event.transaction = nil
        event.serverName = nil
        event.logger = nil
        event.tags = event.tags?.filter { Self.allowedTags.contains($0.key) }
        event.context = event.context?.filter { Self.allowedContexts.contains($0.key) }
        event.breadcrumbs = event.breadcrumbs?.filter { $0.category == Self.breadcrumbCategory }
        for exception in event.exceptions ?? [] {
            exception.value = exception.value.map { Self.isFixedExceptionValue($0) ? $0 : Self.withheld }
            if let mechanism = exception.mechanism {
                mechanism.desc = nil
                mechanism.data = nil
                mechanism.helpLink = nil
            }
            Self.dropSource(of: exception.stacktrace)
        }
        for thread in event.threads ?? [] { Self.dropSource(of: thread.stacktrace) }
        Self.dropSource(of: event.stacktrace)
        return event
    }

    /// Scrubs `breadcrumb` and returns it, or nil (the breadcrumb is dropped) when it is not one of the app's.
    public func apply(_ breadcrumb: Breadcrumb) -> Breadcrumb? {
        guard breadcrumb.category == Self.breadcrumbCategory else { return nil }
        return scrubber.scrub(breadcrumb)
    }

    /// Whether `value` is text the SDK or the kernel writes, never text from the app or its content: a Mach
    /// exception's codes, an app hang or watchdog sentence.
    static func isFixedExceptionValue(_ value: String) -> Bool {
        if value.wholeMatch(of: /Exception \d+, Code (0x)?[0-9a-fA-F]+, Subcode (0x)?[0-9a-fA-F]+/) != nil { return true }
        return value.wholeMatch(
            of: /(App hanging|The OS watchdog terminated|The user or the OS watchdog terminated)[A-Za-z0-9 .,?\-]{0,140}/
        ) != nil
    }

    private static func dropSource(of stacktrace: SentryStacktrace?) {
        for frame in stacktrace?.frames ?? [] {
            frame.contextLine = nil
            frame.preContext = nil
            frame.postContext = nil
            frame.vars = nil
        }
    }
}
