import AppKit
import Carbon.HIToolbox

/// Instance-owned cache of the current TIS keyboard input source's ASCII capability and Unicode
/// layout data, keyed by `NSTextInputContext.current?.selectedKeyboardInputSource`.
///
/// Keying on the synchronous AppKit input-source identifier avoids two CoreFoundation/HIToolbox
/// TIS lookups per keystroke while staying exact immediately after input-source switches, with no
/// global mutable state and no distributed notification observer.
@MainActor
final class RemoteInputTISCache {
    private let currentSourceID: () -> String?
    private let readASCIICapable: () -> Bool
    private let readLayoutData: () -> Data?

    private var cachedSourceID: String?
    private var cachedASCIICapable: Bool?
    private var cachedLayoutData: Data?
    private var layoutLoaded = false

    init(
        currentSourceID: @escaping () -> String? = RemoteInputTISCache.liveSourceID,
        readASCIICapable: @escaping () -> Bool = RemoteInputTISCache.readCurrentASCIICapable,
        readLayoutData: @escaping () -> Data? = RemoteInputTISCache.readCurrentLayoutData
    ) {
        self.currentSourceID = currentSourceID
        self.readASCIICapable = readASCIICapable
        self.readLayoutData = readLayoutData
    }

    func invalidate() {
        cachedSourceID = nil
        cachedASCIICapable = nil
        cachedLayoutData = nil
        layoutLoaded = false
    }

    func isASCIICapable() -> Bool {
        guard let sourceID = currentSourceID() else {
            invalidate()
            return readASCIICapable()
        }
        syncSource(sourceID)
        if let cached = cachedASCIICapable { return cached }
        let value = readASCIICapable()
        cachedASCIICapable = value
        return value
    }

    func unicodeLayoutData() -> Data? {
        guard let sourceID = currentSourceID() else {
            invalidate()
            return readLayoutData()
        }
        syncSource(sourceID)
        if layoutLoaded { return cachedLayoutData }
        let data = readLayoutData()
        cachedLayoutData = data
        layoutLoaded = true
        return data
    }

    func layoutCharacters(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String? {
        guard let data = unicodeLayoutData() else { return nil }
        var carbon = 0
        if modifiers.contains(.shift) { carbon |= shiftKey }
        if modifiers.contains(.option) { carbon |= optionKey }
        if modifiers.contains(.capsLock) { carbon |= alphaLock }
        var deadKeyState: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        let status: OSStatus = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return OSStatus(paramErr) }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            return UCKeyTranslate(
                layout, keyCode, UInt16(kUCKeyActionDown), UInt32((carbon >> 8) & 0xFF), UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, chars.count, &length, &chars
            )
        }
        guard status == noErr else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }

    private func syncSource(_ sourceID: String) {
        guard cachedSourceID != sourceID else { return }
        cachedSourceID = sourceID
        cachedASCIICapable = nil
        cachedLayoutData = nil
        layoutLoaded = false
    }

    private static func liveSourceID() -> String? {
        NSTextInputContext.current?.selectedKeyboardInputSource
    }

    private static func readCurrentASCIICapable() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return true }
        let value = Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue()
        return CFBooleanGetValue(value)
    }

    private static func readCurrentLayoutData() -> Data? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return Data(bytes: bytes, count: CFDataGetLength(data))
    }
}
