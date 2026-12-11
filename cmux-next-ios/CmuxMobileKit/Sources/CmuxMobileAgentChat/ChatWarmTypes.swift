#if os(iOS)
import CmuxMobileModel
import Darwin
import os
import QuartzCore
import SwiftUI

/// `devswitch.chat.openWarmTypes` `deep`: the chat open warm-up's off-main step goes into every
/// type a view's body type is made of.
///
/// Making a body type (`ChatOpenWarmUp.touch`) makes its metadata and the metadata inside it. It
/// does not ask what SwiftUI asks the first time it builds the view on the main thread: whether
/// each tuple element is a view, whether each stored field of each view and modifier is a dynamic
/// property, and each conditional conformance's witness table. Each first answer is a search of
/// every conformance record the process has loaded, and the runtime keeps the answer (yes or no)
/// for the life of the process. `walk` asks them here, on the warm-up's own thread: generic
/// arguments and tuple elements are read from the type's metadata, stored fields come from the
/// runtime's reflection, and each view or modifier found leads to its own body type. Nothing of a
/// view runs and no value is made.
enum ChatWarmTypes {
    /// Read once a launch.
    static let isDeep = DevSwitch.chatOpenWarmTypes.current() == "deep"
    private static let seen = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())
    private static let began = CACurrentMediaTime()
    /// How many types the walks have asked about.
    static var count: Int { seen.withLock { $0.count } }

    /// Returns how many dynamic properties it met (a use for each answer, so none is dropped as dead code).
    @discardableResult
    static func walk(_ root: Any.Type) -> Int {
        var queue: [Any.Type] = [root]
        var properties = 0
        // The runtime's own count of a type's stored fields and the type of each, as `Mirror` reads them.
        let runtime = UnsafeMutableRawPointer(bitPattern: -2)
        let count = dlsym(runtime, "swift_reflectionMirror_recursiveCount").map { unsafeBitCast($0, to: FieldCount.self) }
        let child = dlsym(runtime, "swift_reflectionMirror_recursiveChildMetadata").map { unsafeBitCast($0, to: FieldType.self) }
        var budget = 60_000
        while let type = queue.popLast(), budget > 0 {
            budget -= 1
            // All the walks together: 20 s of the warm-up's own thread at most.
            if budget % 64 == 0, CACurrentMediaTime() - began > 20 { break }
            let id = ObjectIdentifier(type)
            guard seen.withLock({ $0.insert(id).inserted }) else { continue }
            if let view = type as? any View.Type { queue.append(viewBody(view)) }
            if let modifier = type as? any ViewModifier.Type { queue.append(modifierBody(modifier)) }
            if type is any DynamicProperty.Type { properties += 1 }
            // The graph compares a view's fields to skip an update: it asks whether each is Equatable.
            if type is any Equatable.Type { properties += 1 }
            queue.append(contentsOf: inner(type, count, child))
        }
        return properties
    }

    private static func viewBody<V: View>(_ type: V.Type) -> Any.Type { V.Body.self }
    private static func modifierBody<M: ViewModifier>(_ type: M.Type) -> Any.Type { M.Body.self }

    /// The types inside `type`: a generic struct's or enum's arguments, a tuple's elements and a
    /// struct's stored fields. Read from the runtime's metadata layout (64-bit; the ABI is stable):
    /// value metadata is its kind, its type descriptor, then its generic arguments; a tuple's is
    /// its kind, its count, its labels, then a type and an offset for each element.
    private static func inner(_ type: Any.Type, _ fieldCount: FieldCount?, _ fieldType: FieldType?) -> [Any.Type] {
        #if arch(arm64e)
        // Signed metadata pointers: not read by hand.
        return []
        #else
        guard MemoryLayout<Int>.size == 8 else { return [] }
        let metadata = unsafeBitCast(type, to: UnsafeRawPointer.self)
        let kind = metadata.load(as: UInt.self)
        var found: [Any.Type] = []
        switch kind {
        case 0x200, 0x201, 0x202:
            // A struct, an enum or an optional.
            let descriptor = metadata.load(fromByteOffset: 8, as: UnsafeRawPointer.self)
            let flags = descriptor.loadUnaligned(as: UInt32.self)
            if flags & 0x80 != 0 {
                // A generic one: after the descriptor's seven 4-byte fields and the two of its
                // instantiation cache come the counts, then one byte for each parameter.
                let header = descriptor + 36
                let parameters = Int(header.loadUnaligned(as: UInt16.self))
                let kinds = (0..<min(parameters, 64)).map { (header + 8).load(fromByteOffset: $0, as: UInt8.self) }
                // A parameter pack puts its shape before the arguments: left alone.
                if parameters <= 64, kinds.allSatisfy({ $0 & 0x3F == 0 }) {
                    var slot = 0
                    for parameter in kinds where parameter & 0x80 != 0 {
                        let argument = metadata.load(fromByteOffset: 16 + slot * 8, as: UnsafeRawPointer?.self)
                        if let argument { found.append(unsafeBitCast(argument, to: Any.Type.self)) }
                        slot += 1
                    }
                }
            }
            if kind == 0x200, let fieldCount, let fieldType {
                for index in 0..<max(0, min(fieldCount(type), 256)) {
                    var info = FieldInfo()
                    found.append(fieldType(type, index, &info))
                    info.freeFunc?(info.name)
                }
            }
        case 0x301:
            // A tuple.
            let count = min(Int(metadata.load(fromByteOffset: 8, as: UInt.self)), 256)
            for index in 0..<count {
                let element = metadata.load(fromByteOffset: 24 + index * 16, as: UnsafeRawPointer?.self)
                if let element { found.append(unsafeBitCast(element, to: Any.Type.self)) }
            }
        default:
            break
        }
        return found
        #endif
    }
}

/// The runtime's record of one stored field (SwiftShims `_FieldReflectionMetadata`).
private struct FieldInfo {
    var name: UnsafePointer<CChar>?
    var freeFunc: (@convention(c) (UnsafePointer<CChar>?) -> Void)?
    var isStrong = false
    var isVar = false
}

private typealias FieldCount = @convention(thin) (Any.Type) -> Int
private typealias FieldType = @convention(thin) (Any.Type, Int, UnsafeMutablePointer<FieldInfo>) -> Any.Type
#endif
