import CmuxMobileModel
import Foundation

// Settings → Chief → Phone Number over the mobile API (PROTOCOL.md "Chief phone",
// plans/cmux-next/chief-phone-call-DESIGN.md section 3.1). Bearer routes under `/v1/me/chief-phone`.

extension LiveAPI {
    /// `GET /v1/me/chief-phone`.
    public func chiefPhone() async throws -> ChiefPhoneStatus {
        try JSONDecoder().decode(ChiefPhoneStatus.self, from: try await call("GET", "v1/me/chief-phone"))
    }

    /// `PUT /v1/me/chief-phone {enabled}`: false pauses calls, true resumes them.
    public func putChiefPhone(enabled: Bool) async throws {
        _ = try await call("PUT", "v1/me/chief-phone", body: ["enabled": enabled])
    }

    /// `POST /v1/me/chief-phone/number {area_code?}`: the account's one number; answers the new state.
    public func postChiefPhoneNumber(areaCode: String?) async throws -> ChiefPhoneStatus {
        var body: [String: Any] = [:]
        if let areaCode, !areaCode.isEmpty { body["area_code"] = areaCode }
        return try JSONDecoder().decode(ChiefPhoneStatus.self,
                                        from: try await call("POST", "v1/me/chief-phone/number", body: body))
    }

    /// `DELETE /v1/me/chief-phone/number`.
    public func deleteChiefPhoneNumber() async throws {
        _ = try await call("DELETE", "v1/me/chief-phone/number")
    }

    /// `POST /v1/me/chief-phone/owner {number}`: the 6-digit code the owner types after calling the number.
    public func postChiefPhoneOwner(number: String) async throws -> ChiefPhoneStatus.Verify {
        struct Reply: Decodable { var verify: ChiefPhoneStatus.Verify }
        return try JSONDecoder().decode(Reply.self,
                                        from: try await call("POST", "v1/me/chief-phone/owner", body: ["number": number])).verify
    }

    /// `DELETE /v1/me/chief-phone/owner`.
    public func deleteChiefPhoneOwner() async throws {
        _ = try await call("DELETE", "v1/me/chief-phone/owner")
    }

    /// `GET /v1/me/chief-phone/voicemails`. The service answers a bare array; an object with
    /// `voicemails` reads the same.
    public func chiefPhoneVoicemails() async throws -> [ChiefPhoneVoicemail] {
        struct Wrapped: Decodable { var voicemails: [ChiefPhoneVoicemail] }
        let data = try await call("GET", "v1/me/chief-phone/voicemails")
        if let list = try? JSONDecoder().decode([ChiefPhoneVoicemail].self, from: data) { return list }
        return try JSONDecoder().decode(Wrapped.self, from: data).voicemails
    }
}

/// ``ChiefPhoneService`` over ``LiveAPI``: each failure as the ``ChiefPhoneProblem`` the page words.
@MainActor
public final class LiveChiefPhoneService: ChiefPhoneService {
    private let api: LiveAPI

    public init(api: LiveAPI) {
        self.api = api
    }

    public func status() async throws -> ChiefPhoneStatus {
        try await mapped { try await api.chiefPhone() }
    }

    public func getNumber(areaCode: String?) async throws -> ChiefPhoneStatus {
        try await mapped { try await api.postChiefPhoneNumber(areaCode: areaCode) }
    }

    public func releaseNumber() async throws {
        try await mapped { try await api.deleteChiefPhoneNumber() }
    }

    public func setEnabled(_ enabled: Bool) async throws {
        try await mapped { try await api.putChiefPhone(enabled: enabled) }
    }

    public func startOwnerVerification(number: String) async throws -> ChiefPhoneStatus.Verify {
        try await mapped { try await api.postChiefPhoneOwner(number: number) }
    }

    public func removeOwner() async throws {
        try await mapped { try await api.deleteChiefPhoneOwner() }
    }

    public func voicemails() async throws -> [ChiefPhoneVoicemail] {
        try await mapped { try await api.chiefPhoneVoicemails() }
    }

    private func mapped<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as LiveAPI.Failure {
            throw ChiefPhoneProblem.from(status: failure.status, code: failure.code, message: failure.message)
        } catch let error as URLError {
            throw ChiefPhoneProblem.from(urlError: error.code)
        } catch is DecodingError {
            throw ChiefPhoneProblem.unavailable
        }
    }
}

#if os(iOS)
extension LiveCoordinator {
    /// Settings → Chief → Phone Number for this account.
    public func chiefPhoneService() -> LiveChiefPhoneService {
        LiveChiefPhoneService(api: api)
    }
}
#endif
