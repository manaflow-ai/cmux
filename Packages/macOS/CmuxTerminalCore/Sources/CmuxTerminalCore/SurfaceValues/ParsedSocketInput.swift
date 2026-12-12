public import Foundation

/// The classification of one parsed chunk of socket-delivered input.
public enum ParsedSocketInput: Sendable {
    /// Plain bytes forwarded as user input.
    case rawBytes(Data)
    /// A complete terminal string control sequence such as OSC, DCS, PM, or APC.
    case terminalBytes(Data)
    /// A control character translated into a named-key press.
    case key(PendingKeyEvent)
    /// The body of a bracketed paste, without its markers, delivered through
    /// the surface's paste encoder. Marker bytes are reinserted by the destination
    /// surface.
    case pastedText(Data)
}
