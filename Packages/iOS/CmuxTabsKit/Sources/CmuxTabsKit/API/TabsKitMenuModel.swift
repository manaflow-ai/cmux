import Foundation

/// What a host's menu lists, as any `Equatable` value of the host's own
/// (`TabsDataSource.overviewMenuModel()`): equal when the menu's rows would be the same.
public struct TabsKitMenuModel: Equatable {
    private let value: Any
    private let equals: (Any) -> Bool

    public init<Value: Equatable>(_ value: Value) {
        self.value = value
        equals = { ($0 as? Value) == value }
    }

    /// The host's value, as it made it.
    public func value<Value>(as _: Value.Type) -> Value? { value as? Value }

    public static func == (a: Self, b: Self) -> Bool { a.equals(b.value) }
}
