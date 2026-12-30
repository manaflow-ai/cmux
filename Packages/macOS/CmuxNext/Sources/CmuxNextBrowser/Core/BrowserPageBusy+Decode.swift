import CmuxNextCompat
import Foundation

nonisolated extension BrowserPageBusy {
    private struct ProbePayload: Decodable {
        let audio: Bool
        let capturing: Bool
        let form: Bool?
        let unload: Bool
        let handler: Bool
        let rtc: Bool
        let device: Bool
        let opaque: Bool

        private enum CodingKeys: String, CodingKey {
            case audio, capturing, form, unload, handler, rtc, device, opaque
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            audio = (try? container.decodeIfPresent(Bool.self, forKey: .audio)) ?? false
            capturing = (try? container.decodeIfPresent(Bool.self, forKey: .capturing)) ?? false
            form = try? container.decodeIfPresent(Bool.self, forKey: .form)
            unload = (try? container.decodeIfPresent(Bool.self, forKey: .unload)) ?? false
            handler = (try? container.decodeIfPresent(Bool.self, forKey: .handler)) ?? false
            rtc = (try? container.decodeIfPresent(Bool.self, forKey: .rtc)) ?? false
            device = (try? container.decodeIfPresent(Bool.self, forKey: .device)) ?? false
            opaque = (try? container.decodeIfPresent(Bool.self, forKey: .opaque)) ?? false
        }
    }

    /// Decodes the pageBusy probe JSON off the caller's actor.
    @concurrent
    static func decodeProbe(_ json: String) async throws -> BrowserPageBusy {
        guard let payload = try? JSONCoders.decode(ProbePayload.self, from: Data(json.utf8)) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return BrowserPageBusy(
            audio: payload.audio, capturing: payload.capturing, editedForm: payload.form,
            beforeUnload: payload.unload, unloadHandler: payload.handler,
            webRTC: payload.rtc, connectedDevice: payload.device, unreadableFrame: payload.opaque
        )
    }

    /// Decodes the fieldProbe JSON (`[String: Bool]`) off the caller's actor.
    @concurrent
    public static func decodeFieldProbe(_ json: String) async -> [String: Bool]? {
        try? JSONCoders.decode([String: Bool].self, from: Data(json.utf8))
    }
}
