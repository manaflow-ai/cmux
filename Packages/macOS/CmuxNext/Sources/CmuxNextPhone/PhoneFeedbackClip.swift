public import Foundation

/// A finished recording packaged as product feedback: one Markdown message
/// plus the files to attach (video, poster). The App posts it into the Home
/// chat in one click ("Send to Chief"). `cmux-phone-core`'s `feedback_clip` writes both; Swift passes its localized strings.
public struct PhoneFeedbackClip: Sendable, Hashable {
    public let recording: PhoneRecording
    public let markdown: String
    /// Video first, then the poster frame when there is one.
    public let attachments: [URL]

    /// `log`: the recording's `device-log.ndjson`, whose newest error lines the message quotes.
    public init(_ recording: PhoneRecording, log: Data? = nil) {
        self.recording = recording
        var fields: [String: Any] = ["recording": PhoneRules.field(PhoneRecordingWire(recording)),
                                     "folder_url": recording.folder.absoluteString, "strings": Self.strings]
        if let log { fields["log_ndjson"] = PhoneRules.text(log) }
        let clip = try? PhoneRules.reply(Clip.self, "feedback_clip", fields, what: "the feedback clip")
        markdown = clip?.markdown ?? ""
        attachments = (clip?.attachments ?? [recording.video]).map { recording.folder.appendingPathComponent($0) }
    }

    /// Builds the clip and reads the log from the recording's folder.
    public static func load(_ recording: PhoneRecording) -> PhoneFeedbackClip {
        PhoneFeedbackClip(recording, log: recording.logURL.flatMap { try? Data(contentsOf: $0) })
    }

<<<<<<< Updated upstream
    private static var strings: [String: String] {
        ["title": String(localized: "phone.feedback.title", defaultValue: "Phone feedback", bundle: .localizedModule),
         "inputs": String(localized: "phone.feedback.inputs", defaultValue: "%lld inputs, %lld taps", bundle: .localizedModule),
         "steps": String(localized: "phone.feedback.steps", defaultValue: "Steps:", bundle: .localizedModule),
         "log_errors": String(localized: "phone.feedback.logErrors", defaultValue: "Log errors:", bundle: .localizedModule),
         "folder": String(localized: "phone.feedback.folder", defaultValue: "Recording folder:", bundle: .localizedModule)]
=======
    static func summary(_ recording: PhoneRecording, logTail: PhoneLogTail?) -> String {
        let device = recording.device
        let taps = recording.events.filter { $0.kind == "tap" }.count
        var lines: [String] = []
        let title = String(localized: "phone.feedback.title", defaultValue: "Phone feedback", bundle: .localizedModule)
        lines.append("**\(title)**: \(device.name) (\(device.model), \(device.osVersion)) · \(clock(recording.duration)) · "
            + String(format: String(localized: "phone.feedback.inputs", defaultValue: "%lld inputs, %lld taps", bundle: .localizedModule),
                     Int64(recording.events.count), Int64(taps)))
        let notes = recording.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            lines.append("")
            lines.append(notes)
        }
        if !recording.events.isEmpty {
            lines.append("")
            lines.append(String(localized: "phone.feedback.steps", defaultValue: "Steps:", bundle: .localizedModule))
            for event in recording.events.prefix(30) { lines.append("- \(clock(event.at)) \(describe(event))") }
            if recording.events.count > 30 { lines.append("- …") }
        }
        if let logTail, !logTail.lines.isEmpty {
            lines.append("")
            lines.append(String(localized: "phone.feedback.logErrors", defaultValue: "Log errors:", bundle: .localizedModule))
            lines.append("```")
            for line in logTail.lines { lines.append("[\(line.level)] \(line.process): \(line.message)") }
            lines.append("```")
        }
        lines.append("")
        lines.append(String(localized: "phone.feedback.folder", defaultValue: "Recording folder:", bundle: .localizedModule)
            + " [\(recording.id)](\(recording.folder.absoluteString))")
        return lines.joined(separator: "\n")
>>>>>>> Stashed changes
    }

    private struct Clip: Decodable {
        let markdown: String
        let attachments: [String]
    }
}
